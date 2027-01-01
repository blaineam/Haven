package com.blaineam.haven.core

import android.content.Context
import android.util.Base64
import android.util.Log
import com.blaineam.haven.BuildConfig
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.SnapshotStateList
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import uniffi.haven_ffi.CircleUpgradeOffer
import uniffi.haven_ffi.HavenNode
import uniffi.haven_ffi.HavenSocial
import uniffi.haven_ffi.InboundListener
import uniffi.haven_ffi.RelayClient
import uniffi.haven_ffi.TrackRefFfi
import uniffi.haven_ffi.httpAuthHeader
import uniffi.haven_ffi.parseLink
import java.io.File
import java.security.MessageDigest

private const val TAG = "HavenNet"

/** Contacts whose rosters we pull per sync pass, and how long before re-asking the same one.
 *  Both exist to keep an unresolvable contact from being re-dialled every tick forever — see the
 *  bounding note where the pull is kicked off. */
private const val ROSTER_PULL_PER_PASS = 3
private const val ROSTER_PULL_BACKOFF_MS = 600_000L   // 10 min
/// Floor between two epoch-change re-seals. The re-seal is a hybrid PQ signature per event, so a
/// burst of roster changes (a fleet all registering devices at once) must coalesce into one pass.
private const val RESEAL_MIN_INTERVAL_MS = 30_000L

/** How long before re-asking the public directory about the same account (`resolveMissingDeviceIds`).
 *  Most contacts have simply never published, so an unthrottled lookup would fire a DNS round-trip
 *  per member per sync tick and learn nothing. iOS parity. */
private const val DISCOVERY_RETRY_MS = 600_000L   // 10 min

/** Events per circle handed to my own other devices by the catch-up sweep. Bounded because the
 *  sweep RE-SEALS every envelope it sends — real CPU per item, not a cheap re-broadcast. */
private const val OWN_DEVICE_CATCHUP_LIMIT = 50u
private const val HELD_REOFFER_MS = 120_000L
const val DEFAULT_CIRCLE = "default"

/** A known contact (their verified identity + display name). */
data class Contact(val idHex: String, val name: String, val verifyHex: String)

/** Someone who said hello but we haven't approved yet. */
data class PendingRequest(
    val idHex: String, val name: String, val verifyHex: String, val bundle: ByteArray,
    /** The circle grant the held hello carried — approval applies THIS circle, not just default
     *  (an invite into a named circle used to land its approved member in default only). */
    val circleId: String = DEFAULT_CIRCLE, val circleName: String = "",
)

/**
 * Live media-sync counters, kept OUT of [HavenNet.feedVersion] so incrementing them never
 * re-renders the feed (that was the sync-time lag on iOS). Only the tap-to-open sync-detail
 * sheet observes these, so a burst of media events recomposes just that sheet — parity with the
 * iOS `SyncMetrics` observable (FeedView.swift). Backed by Compose `mutableIntStateOf` so a
 * Composable that reads them is scoped to only itself.
 */
object SyncMetrics {
    val mediaOut = mutableIntStateOf(0)       // media items served/pushed to a requester
    val mediaIn = mutableIntStateOf(0)        // media items fully received + stored
    val mediaPending = mutableIntStateOf(0)   // media refs still missing locally
    val nearbyPeers = mutableIntStateOf(0)    // connected nearby-mesh peers (Android↔Android)
    // Bumped on any sync I/O so the UI can show a LIVE "syncing now" pulse even between the
    // coarse pending/in/out counters — the "something is actively happening" signal.
    val lastActivityMs = mutableStateOf(0L)

    fun incOut() { mediaOut.intValue += 1; poke() }
    fun incIn() { mediaIn.intValue += 1; poke() }
    fun setPending(n: Int) { mediaPending.intValue = n }
    fun setNearbyPeers(n: Int) { nearbyPeers.intValue = n }
    /** Mark that sync I/O just happened (a put/get/list/chunk) — drives the live activity pulse. */
    fun poke() { lastActivityMs.value = System.currentTimeMillis() }
}

/**
 * The Android counterpart of the iOS FeedStore networking core: owns the [HavenSocial] engine
 * and the [HavenNode] iroh transport, speaks the byte-exact [Wire] protocol, and drives the
 * Hello/Event handshake so an Android phone forms circles and exchanges posts with an iPhone.
 *
 * Connect model (one approval, MITM-guarded):
 *   - Scanning a friend's QR records "I initiated <node>, expect <verifyHex>" and sends them a
 *     Hello (carrying our bundle) over iroh.
 *   - An inbound Hello from a node we initiated, whose bundle hash matches, is auto-accepted.
 *   - An inbound Hello we did NOT initiate becomes a [pending] request for the user to approve.
 */
object HavenNet : InboundListener {
    private lateinit var appContext: Context
    private lateinit var core: HavenCore
    private lateinit var profile: ProfileStore
    private lateinit var social: HavenSocial
    @Volatile private var node: HavenNode? = null
    private val nodeStartLock = Any()
    private var nodeStarting = false
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /**
     * The UI's author actions (post, DM, react, comment, edit, unsend) run HERE when called from
     * main. Each one signs through the engine (waiting on its lock behind any background ingest),
     * exports the whole state to disk and fans the envelope out — seconds on a loaded device, which
     * a tap on main turned into an "Input dispatching timed out" ANR. One serial lane, so a user's
     * actions still land in the order they were made (a post before the reaction to it). Callers
     * already off main (the QA driver, importers, workers) keep running inline.
     */
    private val authorLane = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "haven-author").apply { isDaemon = true }
    }
    private fun onMainThread(): Boolean = android.os.Looper.myLooper() == android.os.Looper.getMainLooper()
    /** Run [block] on [authorLane] when called from main, inline otherwise. True = it was handed off. */
    private fun authorOffMain(block: () -> Unit): Boolean {
        if (!onMainThread()) return false
        authorLane.execute { runCatching(block).onFailure { Log.w(TAG, "author action failed", it) } }
        return true
    }
    /** DERP URLs the live messaging node was bound with (fabric soft-rebind). */
    @Volatile private var fabricBoundUrls: List<String> = emptyList()
    @Volatile private var fabricRebindGen: Long = 0
    @Volatile private var fabricRebindInFlight: Boolean = false

    // Observable UI state.
    val contacts: SnapshotStateList<Contact> = mutableStateListOf()
    val pending: SnapshotStateList<PendingRequest> = mutableStateListOf()
    val blocked: SnapshotStateList<String> = mutableStateListOf()
    var internetActive = mutableStateOf(false); private set
    var started = mutableStateOf(false); private set
    var feedVersion = mutableStateOf(0); private set   // bump to recompose the feed
    var relayActive = mutableStateOf(false); private set

    /**
     * Present the offline demo as a healthy, connected circle for the hero shots — the three flags
     * the connection chip reads, set without a node. iOS parity (`FeedStore.seedDemoIfNeeded`).
     *
     * Needed because `haven_demo` now implies `haven_no_net`: the synthetic cast must never reach a
     * real peer, so [start] returns early and `started` would otherwise leave every Play Store
     * screenshot showing an amber "Connecting" chip. DEBUG-only by construction — nothing outside
     * the demo seeder calls it, and [HavenOffline] cannot be armed in a release build at all.
     */
    fun presentDemoConnected() {
        if (!HavenOffline.enabled) return
        started.value = true
        internetActive.value = true
        relayActive.value = true
    }
    @Volatile var isForeground = false   // set by the UI lifecycle; suppresses notifications when open   // true once a mailbox put/get succeeds

    // Circle relay/mailbox: circleId -> ORDERED list of relay node hexes. Posts are mirrored to
    // every relay (redundancy) and read from all of them (graceful fallback if one is down) —
    // parity with the desktop `relays: HashMap<String, Vec<String>>`.
    // Read on IO threads while announces / forgets / self-sync write it — see [RelayNodeMap].
    private val relayNodes = RelayNodeMap.newMap()
    /** Relay node ids announced TO us as relays this process (frame 19) — never superseded as stale
     *  account ids; see [RelayNodeMap.supersededAccountRelays]. */
    private val announcedRelayNodes: MutableSet<String> = SharedCollections.set()
    /** Relays the user explicitly FORGOT/deactivated — auto-learn (frame-19 announce / SelfSync) must
     *  not resurrect a *deactivated* relay passively, or Forget is a visible no-op. A deliberate
     *  re-announce DOES reactivate it (handleRelayNode). Cleared on explicit re-adoption / reactivation.
     *  Mirrors iOS `suppressed`. */
    private val suppressedRelays = SharedCollections.set()

    /** When each relay was FORGOTTEN (unix ms), for LWW against a re-announce's addedAt. A re-add
     *  NEWER than the forget reactivates; a forget newer than the last add keeps it dead — so a relay's
     *  owner merely REOPENING the app (re-announcing the relay's older adoption time) can't resurrect a
     *  relay the user deleted. Mirrors iOS `forgotAt`. */
    private val forgotAtRelays = SharedCollections.map<Long>()

    /** Relays we deliberately RE-ADDED after a deletion (hex → re-add unix ms). Published via self-sync as
     *  a CLEAR so a sibling's stale deletion tombstone doesn't re-forget a relay we brought back — without
     *  it a grow-only relay tombstone would re-forget a re-added relay on every sibling's sync pass, forever
     *  (the "I delete a relay and it keeps coming back" bug in reverse). Mirrors iOS `clearedRelayForgets`. */
    private val clearedRelayForgets = SharedCollections.map<Long>()

    private fun relayForgottenAtMs(hex: String): Long = forgotAtRelays[hex.lowercase()] ?: 0L
    private fun relayAddedAtMs(hex: String): Long = relayEntries[hex]?.addedAtMs ?: 0L

    /**
     * One configured relay: a Haven relay node (isS3=false) or an S3 bucket transport (isS3=true).
     * `hex` is the 64-char node id for a Haven relay, or a synthetic "s3:<bucket>" id for an S3 entry,
     * so the same map can address both kinds. DEACTIVATE-NOT-ERASE: "removing" a relay flips `active`
     * to false and keeps the config (name + which circles use it) so it can be reactivated without
     * re-pasting. Only [purgeStaleRelays] erases — and only entries that are BOTH inactive AND unseen
     * for > 7 days. Mirrors iOS `RelayEntry`/`RelayMailboxStore`.
     */
    data class RelayEntry(
        val hex: String,
        val name: String,
        val active: Boolean,
        val lastSeenMs: Long,
        val isS3: Boolean,
        /** Plain-HTTP interface of this relay (LAN + optional public URLs) — the DEFAULT cross-NAT
         *  media transport (the iroh blob ALPN drops datagrams on pure-relay cross-NAT paths).
         *  Learned from the sealed announce; empty = iroh-only relay. */
        val httpUrls: List<String> = emptyList(),
        /** Shared relay secret folded into each request signature (travels ONLY inside sealed
         *  announces, and is never put on the wire — see httpAuth). */
        val httpToken: String = "",
        /** When this relay was last (re-)ADOPTED (unix ms). Rides the announce so a member who FORGOT
         *  it earlier reactivates only on a NEWER re-add (LWW); a stale echo carries the older stamp and
         *  loses. 0 = unknown (legacy). Mirrors iOS `RelayEntry.addedAtMs`. */
        val addedAtMs: Long = 0,
        /** Public HTTPS URL of this relay's embedded iroh-relay (DERP) fabric role. When set, peers
         *  prefer it over n0 for NAT fallback. Empty = use n0 (or another relay's DERP). */
        val derpUrl: String = "",
        /** Public TURN URLs for WebRTC ICE (`turn:host:port`). */
        val turnUrls: List<String> = emptyList(),
        /** TURN username (default `haven`). */
        val turnUser: String = "",
        /** TURN password (long-lived secret). Travels only inside sealed announces. */
        val turnPass: String = "",
        /** True when the OWNER added this relay (typed/scanned it, hosted it on this device). False
         *  when only a circle announcement introduced it. Only an owner-added relay may be reached at,
         *  or describe itself at, a private / tailnet address; an announced relay is judged by the
         *  public-https rule every time, so merely being "held" never promotes it. Entries saved
         *  before this field existed decode as true (see [RelayEntryCodec]). */
        val ownerAdded: Boolean = false,
        /** Set by the upgrade settle for an entry that lost owner trust but whose provenance is really
         *  unknown (a public-looking DNS name: an announcement or a split-horizon home network could both
         *  explain it). It does nothing by itself: only if a connection to the relay is later refused
         *  because the name resolves to a private or tailnet address is the owner asked, once, whether to
         *  keep using it on their home network. Cleared by that answer or by the owner adding the relay. */
        val ownerTrustUnsure: Boolean = false,
    )
    /** Per-relay metadata records, keyed by hex. The config survives deactivation here. */
    /**
     * ConcurrentHashMap, not HashMap. This is written from the sync loop and every inbound frame
     * handler (relay announces, health probes, adoptions) and read from the Compose UI thread by the
     * Relays hub. A plain HashMap resizing under a concurrent read hands back garbage — including a
     * NULL for a value the type system swears is non-null — and that is precisely how opening
     * Settings crashed:
     *
     *   NullPointerException: 'boolean RelayEntry.getActive()' on a null object reference
     *     at HavenNet$allRelayEntries$$inlined$compareByDescending$1.compare
     *     at SettingsScreenKt.RelaysHubCard
     *
     * ConcurrentHashMap also forbids null values outright, so the corruption cannot reappear in that
     * shape even if a new write path is added later.
     */
    private val relayEntries = java.util.concurrent.ConcurrentHashMap<String, RelayEntry>()
    /** The all-circles default relay (every present + future circle inherits it). "" = none. */
    private var defaultRelayHex: String = ""
    /** Erase inactive+unseen relay entries after this long (parity with iOS staleAfterMs). */
    private val RELAY_STALE_AFTER_MS = 7L * 24 * 3600 * 1000
    private val relayClients = java.util.concurrent.ConcurrentHashMap<String, RelayClient>()
    /** One lock PER relay. A dial can take half a minute when the relay is away, and a single lock for all
     *  of them made every other relay wait for it. */
    private val relayLocks = java.util.concurrent.ConcurrentHashMap<String, Mutex>()
    private fun relayMutex(nodeHex: String): Mutex = relayLocks.getOrPut(nodeHex) { Mutex() }

    // Mailbox keys already ingested or confirmed uploaded — PERSISTED (parity with iOS). In-memory
    // only, every cold start treated the whole mailbox as new and re-downloaded + re-verified every
    // envelope (a real circle had accumulated ~6700 entries for 88 events → a 30-second cold start,
    // all burned on crypto for duplicates the engine then dropped). Loaded lazily, saved debounced.
    private val seenMailbox = SharedCollections.set()
    private var seenMailboxLoaded = false
    private var seenMailboxSavePending = false
    private val seenMailboxFile: File get() = File(appContext.filesDir, "haven_mailbox_seen.txt")
    private fun ensureSeenMailboxLoaded() {
        if (seenMailboxLoaded) return
        seenMailboxLoaded = true
        runCatching { if (seenMailboxFile.exists()) seenMailbox.addAll(seenMailboxFile.readLines().filter { it.isNotBlank() }) }
    }
    /** Record a mailbox key as seen and schedule one debounced save for the burst. */
    private fun markMailboxSeen(key: String) {
        ensureSeenMailboxLoaded()
        // Always insert into the in-memory set first so concurrent 2s live-call pollers cannot
        // re-process the same key while a disk save is pending.
        val inserted = synchronized(seenMailbox) { seenMailbox.add(key) }
        if (!inserted) return
        if (seenMailboxSavePending) return
        seenMailboxSavePending = true
        scope.launch {
            kotlinx.coroutines.delay(2_000)
            seenMailboxSavePending = false
            val snap = synchronized(seenMailbox) { seenMailbox.joinToString("\n") }
            runCatching { seenMailboxFile.writeText(snap) }
        }
    }

    private fun isMailboxSeen(key: String): Boolean {
        ensureSeenMailboxLoaded()
        return synchronized(seenMailbox) { seenMailbox.contains(key) }
    }

    /** Force the (debounced-elsewhere) seen-set to disk now. */
    private fun saveSeenMailboxNow() {
        val snap = synchronized(seenMailbox) { seenMailbox.joinToString("\n") }
        runCatching { seenMailboxFile.writeText(snap) }
    }

    /**
     * ONE-SHOT repair for keys the old poll loop wrongly marked seen. It used to
     * `markMailboxSeen` BEFORE `receive()` ran, so an envelope that arrived before its key commit
     * (or its sender's roster) was buffered — or dropped — and its key was still burned as seen,
     * never to be retried: the classic "banner arrived, message didn't" shape. Forget DM content
     * keys (where the symptom bites — a DM has exactly two members, so a commit-before-content
     * race is common) so the next poll re-GETs them and the mark-after-ingest contract takes over;
     * keep `__live__` (claimed call frames must not re-dispatch). Deliberately NOT every circle's
     * content: a key whose envelope DID ingest re-downloads as a duplicate (receive() == false)
     * and is never re-marked, so a full forget would turn every poll into a full mailbox
     * re-download. Mirrors iOS `SharedStore.repairLinkedHostMailboxSeenOnce`.
     */
    /** ONE-SHOT storm-burn repair (iOS `repairStormBurnedSeenOnce` parity): builds that marked
     * keys seen before the engine state persisted burned keys whose events -- including friends'
     * KEY COMMITS -- never landed when a kill hit the gap. Clear the whole mailbox seen-set once
     * (live-call lanes kept) so everything re-drains under mark-after-persist. */
    private fun repairStormBurnedSeenOnce() {
        val flag = "haven.repair.stormBurnedSeen.v1"
        if (prefs.getBoolean(flag, false)) return
        prefs.edit().putBoolean(flag, true).apply()
        ensureSeenMailboxLoaded()
        val removed = synchronized(seenMailbox) {
            val before = seenMailbox.size
            seenMailbox.retainAll { it.contains("/__live__/") }
            before - seenMailbox.size
        }
        if (removed > 0) {
            Log.i(TAG, "mailbox seen: storm-burn repair forgot $removed keys -- full re-drain")
            saveSeenMailboxNow()
        }
    }

    private fun repairMailboxSeenOnce() {
        val flag = "haven.repair.mailboxSeen.v1"
        if (!prefs.getBoolean(flag, false)) {
            prefs.edit().putBoolean(flag, true).apply()
            ensureSeenMailboxLoaded()
            val removed = synchronized(seenMailbox) {
                val before = seenMailbox.size
                seenMailbox.retainAll { key ->
                    // Keep non-DM and live-call frames; drop DM content + hellos so commits re-apply.
                    if (!key.contains("/dm:") && !key.contains("/dm%3A")) return@retainAll true
                    key.contains("/__live__/")
                }
                before - seenMailbox.size
            }
            if (removed > 0) {
                Log.i(TAG, "mailbox seen: one-shot repair forgot $removed DM keys (mark-after-ingest)")
                saveSeenMailboxNow()
            }
        }
        // ONE-SHOT #2: forget every seen `__hello__` key (the DM repair above only covered `dm:`
        // circles). Senders used to park hellos on transport/device-id slots; the poll filed those
        // as "someone else's — just mark" and burned the key, so the account-slot re-address never
        // got a second look at hellos already fetched — and a hello whose [handleHello] bailed
        // early (a removal tombstone since lifted, a bundle race) was burned the same way. That is
        // a circle INVITE lost to the seen-set. Hellos are idempotent to re-handle (acceptContact
        // upserts, the pending list dedupes, the reply path no-ops for known contacts), so the
        // price is one re-GET per hello blob, once.
        val helloFlag = "haven.repair.helloSeen.v1"
        if (!prefs.getBoolean(helloFlag, false)) {
            prefs.edit().putBoolean(helloFlag, true).apply()
            ensureSeenMailboxLoaded()
            val removed = synchronized(seenMailbox) {
                val before = seenMailbox.size
                seenMailbox.removeAll { it.contains("/__hello__/") }
                before - seenMailbox.size
            }
            if (removed > 0) {
                Log.i(TAG, "mailbox seen: one-shot repair forgot $removed hello keys (account-slot re-claim)")
                saveSeenMailboxNow()
            }
        }
        // ONE-SHOT #3 (v2): earlier builds also marked hellos seen at CLAIM time even when
        // [handleHello] HELD them (connection-approval gate, transient engine failure) — the
        // circle grant riding the hello was consumed without ever applying (the E2E-stub
        // "invite never lands" symptom). Now that routeMailboxEntry marks only CONSUMED hellos,
        // sweep the polluted marks once more so grants still sitting in a mailbox (own store or
        // a friend's relay) get re-offered and re-judged. Re-handling is idempotent for the same
        // reasons as #2. Mirrors iOS SharedStore.repairHelloSeenOnce v2.
        val helloFlagV2 = "haven.repair.helloSeen.v2"
        if (!prefs.getBoolean(helloFlagV2, false)) {
            prefs.edit().putBoolean(helloFlagV2, true).apply()
            ensureSeenMailboxLoaded()
            val removed = synchronized(seenMailbox) {
                val before = seenMailbox.size
                seenMailbox.removeAll { it.contains("/__hello__/") }
                before - seenMailbox.size
            }
            if (removed > 0) {
                Log.i(TAG, "mailbox seen: hello repair v2 forgot $removed keys (mark-on-consume)")
                saveSeenMailboxNow()
            }
        }
    }

    /**
     * Per-relay exponential-backoff health (5s → 5m), keyed by node hex — drives graceful
     * fallback. A relay that fails to connect/put/list/get is parked in a backoff window so we
     * stop hammering a dead relay and quietly use the others, then retry it later so a relay that
     * comes back is picked up again automatically. Mirror of desktop relayhealth.rs.
     */
    private class RelayHealth {
        var fails = 0
        var nextRetryMs = 0L   // earliest epoch-ms we'll try again; 0 = available now
        fun available(nowMs: Long): Boolean = nowMs >= nextRetryMs
        var lastSuccessMs = 0L   // proof-of-life stamp; gates what we re-announce to the circle
        fun recordSuccess() { fails = 0; nextRetryMs = 0L; lastSuccessMs = System.currentTimeMillis() }
        fun provenAlive(nowMs: Long, withinMs: Long): Boolean =
            lastSuccessMs > 0 && nowMs - lastSuccessMs <= withinMs
        fun recordFailure(nowMs: Long) {
            // ONE OUTAGE, ONE STRIKE: a failure inside an already-armed window is another in-flight op
            // seeing the same outage — don't escalate on it (iOS RelayBackoffStep / desktop relayhealth.rs).
            if (fails > 0 && nowMs < nextRetryMs) return
            fails += 1
            // Don't park a relay on the FIRST failure — a single transient miss/timeout mid-transfer (common
            // over a DERP relay for a large chunked video) shouldn't lock the relay out for the rest of the
            // sync, stranding every remaining chunk with client=NULL. Only start backing off on sustained
            // failure. With the reused warm BlobClient connection, retrying costs no new dial.
            if (fails < 2) { nextRetryMs = 0L; return }
            val shift = minOf(fails - 2, 6)   // cap the exponent so the shift never overflows
            val backoff = minOf(BASE_BACKOFF_MS shl shift, MAX_BACKOFF_MS)
            nextRetryMs = nowMs + backoff
        }
        companion object {
            const val BASE_BACKOFF_MS = 1_500L      // 2nd failure → 1.5s cool-off (gentle; reused conn)
            const val MAX_BACKOFF_MS = 120_000L     // capped at 2 minutes
        }
    }
    private val relayHealth = SharedCollections.map<RelayHealth>()

    // node ids we initiated a connect to (scanned their QR) → expected verify hash.
    //
    // PERSISTED, and re-sent on the sync cadence until they answer. Both matter, and neither used
    // to be true: this was an in-memory map written once by connectByLink and never touched again,
    // so adding a friend sent exactly ONE hello. If the reply didn't make it back on that single
    // attempt the handshake was simply dead — no retry, ever — and Android kills backgrounded
    // processes readily, which dropped the map entirely and cost a late hello-back its auto-accept.
    //
    // A one-shot dial is worst exactly where friendships start: the other side has to TAP APPROVE,
    // which takes seconds to minutes, and a peer on cellular sits behind CGNAT with no inbound
    // reachability — the NAT binding our single hello opened is long gone by the time they answer,
    // and a new friendship has no relay mailbox to fall back on. iOS never hit this because adding
    // by link records a CONTACT immediately, which enrols it in the every-tick hello sweep; Android
    // deliberately waits for the hello-back before creating one, so it fell out of every retry path.
    // Re-sending keeps punching an outbound hole so their delayed answer has somewhere to land.
    private val initiated = SharedCollections.map<String>()
    private val initiatedAt = SharedCollections.map<Long>()
    /** Stop re-dialling a handshake nobody ever answered (they declined, or the link went stale). */
    private val initiatedTtlMs = 48L * 60 * 60 * 1000

    private fun loadInitiated() {
        val raw = prefs.getString("initiated", null) ?: return
        runCatching {
            val o = org.json.JSONObject(raw)
            for (k in o.keys()) {
                val e = o.getJSONObject(k)
                initiated[k] = e.optString("v", "")
                initiatedAt[k] = e.optLong("t", System.currentTimeMillis())
            }
        }
    }
    private fun saveInitiated() {
        val o = org.json.JSONObject()
        for ((k, v) in initiated) {
            o.put(k, org.json.JSONObject().put("v", v).put("t", initiatedAt[k] ?: System.currentTimeMillis()))
        }
        prefs.edit().putString("initiated", o.toString()).apply()
    }
    private fun forgetInitiated(idHex: String) {
        // Both removes must run — `or` here would bind tighter than `!=` and reparse the whole
        // thing as `remove(idHex) != (null or ...)`.
        val hadKey = initiated.remove(idHex) != null
        val hadStamp = initiatedAt.remove(idHex) != null
        if (hadKey || hadStamp) saveInitiated()
    }

    // Keyed by node id so a NEW identity never inherits a previous identity's events (the social
    // store isn't tied to the seed otherwise — that let an old friendship's posts leak in).
    // The keyed state file is SEALED at rest (see SealedState): `.sealed` is the copy of record, `.bin`
    // the plaintext it replaces, read once and migrated.
    private val stateFile: File get() = File(appContext.filesDir, "haven_social_state_${core.nodeIdHex}.bin")
    private val sealedStateFile: File get() = File(appContext.filesDir, "haven_social_state_${core.nodeIdHex}.sealed")
    private val legacyStateFile: File get() = File(appContext.filesDir, "haven_social_state.bin")
    @Volatile private var stateStoreFor: Pair<String, SealedStateFile>? = null
    /** The sealed store for THIS identity's state (rebuilt if the identity or the files dir changes). */
    private val stateStore: SealedStateFile get() {
        val id = sealedStateFile.path
        stateStoreFor?.let { (forId, store) -> if (forId == id) return store }
        val files = appContext.filesDir
        val key = StateKey(
            File(files, STATE_KEY_FILE),
            KeystoreKeyWrapper(allowCreate = { !File(files, STATE_KEY_FILE).exists() }),
            sealedDataExists = { files.listFiles()?.any { it.name.startsWith("haven_social_state_") && it.name.endsWith(".sealed") } == true },
            quarantineUnopenable = { StateQuarantine.moveAside(files, System.currentTimeMillis()) },
        )
        val record = PrefsGenerationRecord(
            appContext.getSharedPreferences("haven.statecheck", Context.MODE_PRIVATE), sealedStateFile.name,
        )
        return SealedStateFile(sealedStateFile, stateFile, key, record).also { stateStoreFor = id to it }
    }
    private const val STATE_KEY_FILE = "haven_state_key.wrapped"
    /** The engine state as last saved (opened from the sealed copy of record), for tests. */
    internal fun savedStateForTest(): ByteArray? = (stateStore.load() as? SealedStateFile.Load.Loaded)?.bytes
    internal fun saveNowForTest(): Boolean = persist()
    private val prefs get() = appContext.getSharedPreferences("haven.contacts", Context.MODE_PRIVATE)

    @Volatile private var ready = false

    /** Lock-free once booted: the ConnectionService / SyncWorker re-entries must not queue on the
     *  monitor behind a boot in flight just to learn it is done (see [EngineBoot]). */
    fun init(context: Context) {
        if (ready) return
        // Every entry point (workers, car, Assistant, FCM) comes through here: never boot an engine while the
        // identity is locked, erasing, or not yet proven readable in this process.
        if (!IdentityGate.ensureOpen(context)) return
        initLocked(context)
    }

    @Synchronized
    private fun initLocked(context: Context) {
        if (ready) return   // atomic: never expose half-initialized state to a concurrent caller
        QaStats.mark("engine_init_start")   // DEBUG launch timeline (e2e `launch`); no-op in release
        appContext = context.applicationContext
        // Must run before any iroh/TLS networking, or the node panics on Android.
        NativeBridge.ensureAndroidContext(appContext)
        core = HavenCore.get(appContext)
        profile = ProfileStore.get(appContext)
        DeviceKeyStore.init(appContext)   // needed by the seedless engine constructor below
        // Engine boot mode (plan §5): a SEEDLESS device has no account master seed — it constructs the
        // engine from the account PUBLIC bundle + its own device seed (the device identity is baked in),
        // and NEVER registers a device or registers for push (the primary owns those). A seeded/legacy
        // device keeps today's path: engine over the account seed, then adopt the device identity.
        RosterEcho.clear()   // a new engine: nothing it holds has been fanned out yet
        social = QaStats.timed("engine_construct") {
            if (core.seedless) {
                HavenSocial.newSeedless(core.bundle, DeviceKeyStore.deviceAccount().secretSeed())
            } else {
                HavenSocial(core.seed)
            }
        }
        LocalMedia.init(appContext)
        RelayEmojiPacks.init(appContext)
        MotionPrefs.init(appContext)
        MyGifs.init(appContext)
        // Posts still waiting for their video: the engine is told BEFORE anything can export, so no
        // sync or backfill hands one to a friend. The list is not part of the engine's own state.
        HeldPostStore.init(appContext)
        syncHeldEvents()
        PostOutbox.init(appContext)
        // Calls (Haven + any other), thermal, Battery Saver → the heavy-media-I/O gate.
        HeavyWorkMonitor.onLifted = { heavyWorkLifted() }
        HeavyWorkMonitor.start(appContext)
        Presign.init(appContext)
        CircleLock.init(appContext)
        CircleRemovals.init(appContext)
        MultiPostGroups.init(appContext)
        ContactRemovals.init(appContext)
        CircleDeletion.init(appContext)
        // Engine runs on this device's UNIQUE identity (parity with iOS configure()); account id stays the
        // sealing/trust anchor + contact handle. Friends resolve it to our device node id via the roster.
        // newSeedless already baked the device identity in, so only the seeded path adopts it here.
        if (!core.seedless) social.useDeviceIdentity(DeviceKeyStore.deviceAccount().secretSeed())
        DeviceCredentialStore.init(appContext)
        DeviceRosterManager.init(appContext)
        SelfSyncCoordinator.init(appContext)
        SelfSyncKeyStore.init(appContext)   // 1.0.7 self-sync key rotation state (docs/SWITCH-FLIP-1.0.7.md §6)
        SelfSyncKeyStore.migrateAtRest()    // a rotated key left in plaintext by an older build → Keystore-sealed
        DmPins.init(appContext)
        DmRead.init(appContext)
        PinnedMediaStore.init(appContext)   // device-pin retention exemption (storage management)
        KeptStoriesStore.init(appContext)   // stories held on my profile past the 24h window
        EvictedMediaStore.init(appContext)  // deliberately-removed refs (no auto-refetch)
        MediaWantedStore.init(appContext)   // refs whose author we asked to put back (frames 31/32)
        ActivityStore.init(appContext)      // in-app activity list (engine rows + connection/circle rows)
        MediaLimits.init(appContext)        // local age/size caps
        // Persisted don't-retry set ONLY. Deliberately starts nothing: the re-optimize pass has no
        // timer, no launch hook and no WorkManager job — a button is its only caller (see the
        // BOUNDING note in MediaReoptimizer).
        MediaReoptimizer.init(appContext)
        // Context only — an interrupted archive import is RESUMED from RootScreen once the engine is
        // actually up (publishing needs it), never from here.
        InstagramImporter.init(appContext)
        ReassemblyStore.init(appContext)    // half-finished media transfers, so they resume not restart
        restoreReassemblies()
        QaStats.timed("restore_state") { restoreState() }
        if (core.seedless) {
            // A seedless device cannot mint a roster or an account-signed profile card. Install the
            // primary's grant: the roster wire VERBATIM (incl. capability trailer — A3) so the engine
            // authorizes this device + rebroadcasts the exact bytes, and the account-signed credential.
            // (The primary's signed profile CARD arrives via self-sync / full-state and is installed by
            // setCachedProfile as soon as we hold it — D8.) NEVER register_device / re-sign anything.
            SeedlessStore.rosterWire()?.let { wire -> runCatching { social.ingestRosterWire(wire) } }
            SeedlessStore.credential()?.let { DeviceCredentialStore.save(it) }
        } else {
            // Self-register AFTER importing persisted state (parity with iOS): registering first wrote a
            // fresh v1 roster that restoreState's higher-version-wins restore then clobbered — so a stale
            // revocation of our own device id in the persisted roster could never be cleared. Registering
            // against the imported roster makes the re-authorization a version-bumped update that
            // propagates (see DeviceList::merge).
            QaStats.timed("register_device") {
                social.registerDevice(DeviceKeyStore.deviceBundle(), DeviceKeyStore.deviceName,
                                      (System.currentTimeMillis() / 1000).toULong())
            }
        }
        loadContacts()
        loadDeviceHints()
        loadInitiated()   // an unanswered handshake must outlive the process that started it
        loadUnopenable()  // don't re-download blobs that already failed to open once
        loadBlocked()
        loadFriendRequests()   // a request nobody has answered yet is still there at the next start
        loadRelayNodes()
        purgeStaleRelays()   // erase relays inactive AND unseen > 7 days (config else survives)
        if (core.seedless) {
            // Adopt the grant's bootstrap relays (AFTER loadRelayNodes, which would else clear them) so
            // the FIRST self-sync has a transport to pull the primary's slot from — the absence-as-
            // deletion guard depends on that slot arriving before any local diff. Later relays converge
            // via the primary's self-synced circle records. Skipped if already adopted (idempotent).
            for (r in SeedlessStore.relays()) {
                val hex = r.trim().lowercase()
                if (hex.length == 64 && !hex.startsWith("s3:") && !relayEntries.containsKey(hex)) {
                    runCatching { adoptRelay(hex, setDefault = defaultRelayHex.isEmpty()) }
                }
            }
        }
        // Restore the last-selected circle (if it still exists), so it survives relaunch.
        val savedCircle = prefs.getString("activeCircle", DEFAULT_CIRCLE) ?: DEFAULT_CIRCLE
        activeCircle.value = if (savedCircle == DEFAULT_CIRCLE ||
            runCatching { social.circles().any { it.id == savedCircle } }.getOrDefault(false)
        ) savedCircle else DEFAULT_CIRCLE
        // 1.0.7 crypto switch-flip: turn ON the new keying now that the engine + device identity + roster
        // are up (docs/SWITCH-FLIP-1.0.7.md). These switches are NOT persisted in the engine, so this runs
        // on EVERY launch. Everything is gated in core — inert (byte-identical to 1.0.6) until a circle /
        // the own-device fleet is fully capable.
        QaStats.timed("apply_crypto_switches") { applyCryptoSwitches() }
        // The history hand-off and media-key senders (DECISIONS D26 / D27) for my other devices.
        HistoryHandoff.shared = HistoryHandoff(handoffHost, File(appContext.filesDir, "haven-handoff"), scope)
        ready = true
        QaStats.mark("engine_ready")
        // Tell the UI the engine exists now.
        //
        // init() is driven from a LaunchedEffect, so it necessarily runs AFTER the first composition:
        // CircleScreen has already called engine.feed() once, caught the lateinit failure, and cached
        // the empty result in a remember() keyed on feedVersion/circlesVersion. Nothing here moved
        // either key, so that empty feed was final — the circle stayed blank until some unrelated
        // event bumped the version, or until the user left the tab and came back and the remember
        // was rebuilt from scratch. (Which is exactly the "tap Messages, tap Circle, now it loads"
        // workaround testers found.) One bump at the end of boot re-reads everything — after main's
        // circle-list cache is primed (see [circlesSnapshot]).
        scope.launch {
            runCatching { social.circles() }.getOrNull()?.let { circlesCache = it }
            withContext(Dispatchers.Main) {
                feedVersion.value++; circlesVersion.value++
                ScheduledStore.fireDue()   // what came due while Haven was closed: only now is there an engine to post it
            }
        }
    }

    /**
     * Re-apply the (non-persisted) 1.0.7 crypto enablers — called from [init] on every launch since the
     * engine is rebuilt each process. Mirrors docs/SWITCH-FLIP-1.0.7.md steps 2–6:
     *  - §3/§4: MLS keying master switch + seed-drop account-key retirement.
     *  - §2: re-pin the creator on every circle I created (the authority root; not persisted as a keying
     *        decision — it rides the authenticated circle definition).
     *  - §5: mark `dm:` circles as per-message live lanes.
     *  - §1: one-time migration of an existing multi-device account to a device-only roster.
     */
    private fun applyCryptoSwitches() {
        // §3 — MLS keying master switch (both device kinds; gated + all-joined inside core).
        runCatching { social.setMlsKeying(true) }
        // §4 — seed-drop account-key RETIREMENT. A seedless device never runs the primary-only content
        // retirement switch, but every device mirrors the self-sync rotation intent (a reader-side op).
        SelfSyncKeyStore.retireSwitchOn = true
        if (!core.seedless) runCatching { social.setSeedDropRetire(true) }
        // My OWN posts are exempt from the auto-delete window: that window is there so a member's
        // disk is not filled by OTHER people's history, and my own feed is my archive. Honoured by
        // `purge_expired` in core since forever, owned by the app — and never once set by any
        // platform, which is how a backdated archive import could be purged the moment it landed.
        runCatching { social.setKeepOwnPosts(true) }
        // §2 + §5 — per-circle re-application.
        val created = createdCircles()
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            if (c.id.startsWith("dm:")) runCatching { social.setCircleLiveLane(c.id, true) }
            if (!core.seedless && created.contains(c.id)) runCatching { social.setCircleCreator(c.id, nodeIdHex) }
        }
        // Collapse any upgraded/duplicated circle at launch into a single row (LWW deletion tombstone).
        reconcileSupersededCircles()
        // §1 — existing multi-device upgraders shed the legacy bare account leaf ONCE.
        maybeRetireAccountLeaf()
        // 1.0.8 — overwrite media a 1.0.7 build device-signed + froze, so friends can open it (once).
        maybeResealOwnMedia()
    }

    /**
     * 1.0.8 media recovery — run ONCE. A 1.0.7 build device-signed my posted media and, because a blob
     * is content-addressed + write-once, froze it so friends could never open it. The core fix re-seals
     * account-signed; this force-re-uploads my OWN media (only what I still hold the plaintext for) to
     * overwrite the stale frozen blob on every reachable destination. Sticky SharedPreferences latch —
     * a fresh 1.0.8+ install never posted a bad blob. Mirrors iOS `MediaRecovery` / desktop
     * `maybe_reseal_own_media`.
     */
    @Volatile private var resealInFlight = false
    private fun maybeResealOwnMedia() {
        if (cryptoPrefs.getBoolean("mediaResealedV108", false) || resealInFlight) return
        resealInFlight = true
        // A content-addressed blob is only repairable by the force-overwrite (normal backfill sees the
        // frozen blob as "present" and skips it forever), and the overwrite lands only on destinations
        // reachable during the pass — so RETRY across launches until every held ref is confirmed on ≥1
        // dest. Capped so a user with no reachable destination (nothing uploaded, nothing to repair)
        // still stops. Runs in a coroutine, one blob at a time (peak RAM ≈ one media file).
        scope.launch {
            val seen = HashSet<String>()
            val held = ArrayList<Pair<String, String>>()   // (circleId, ref) I still hold the plaintext for
            for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
                val feed = runCatching { social.feed(c.id, nowMs(), null) }.getOrDefault(emptyList())
                for (item in feed) {
                    if (!item.isMe) continue
                    for (r in item.media) if (!LocalMedia.isSynthetic(r) && LocalMedia.has(r) && seen.add(r)) held.add(c.id to r)
                    for (cm in item.comments) {
                        if (!cm.isMe) continue
                        for (r in cm.media) if (!LocalMedia.isSynthetic(r) && LocalMedia.has(r) && seen.add(r)) held.add(c.id to r)
                    }
                }
            }
            val done = HashSet(cryptoPrefs.getStringSet("mediaResealRefs", emptySet()) ?: emptySet())
            for ((cid, r) in held) {
                if (done.contains(r)) continue
                if (uploadMedia(cid, r, force = true)) done.add(r)   // a dest accepted the fresh blob → repaired
            }
            val attempts = cryptoPrefs.getInt("mediaResealAttempts", 0) + 1
            // Latch when every repairable ref is confirmed, or after enough tries that a still-failing
            // ref is almost certainly un-repairable (its destination is gone / was never reachable).
            val latched = held.all { done.contains(it.second) } || attempts >= 10
            cryptoPrefs.edit()
                .putStringSet("mediaResealRefs", done)
                .putInt("mediaResealAttempts", attempts)
                .putBoolean("mediaResealedV108", latched)
                .apply()
            if (held.isNotEmpty()) android.util.Log.i("MediaSync", "media recovery: ${done.size}/${held.size} authored blobs re-sealed + overwritten (attempt $attempts)")
            resealInFlight = false
        }
    }

    /** SharedPreferences-backed set of circle ids THIS device created — the circles it may pin itself as
     *  creator of on every launch (§2). Circles created by peers are learned out-of-band by core. */
    private val cryptoPrefs get() = appContext.getSharedPreferences("haven.crypto", Context.MODE_PRIVATE)
    private fun createdCircles(): Set<String> = cryptoPrefs.getStringSet("createdCircles", emptySet()) ?: emptySet()
    /** Did THIS device create [id]? Used by self-sync to stamp the circle's authority-root creator (§2) so
     *  it travels with the authenticated circle definition to my other devices. */
    fun selfSyncCreatedCircle(id: String): Boolean = createdCircles().contains(id)
    private fun markCreatedCircle(id: String) {
        val next = HashSet(createdCircles()); next.add(id)
        cryptoPrefs.edit().putStringSet("createdCircles", next).apply()
    }

    /**
     * MIGRATION (§1) — an existing multi-device account carries a legacy `{account, device}` roster that
     * is grow-only and cannot silently shrink to device-only, so live keying + account-key retirement
     * would strand it at `shadow`. `retire_account_leaf()` mints a higher-version, account-signed roster
     * with the sticky `account-leaf-retired` flag so the roster reaches the device-only shape live keying
     * requires. Gated + idempotent in core (a no-op until the fleet is fully capable), guarded here by a
     * one-time SharedPreferences flag. A fresh device-only install registers device-only from day one and
     * skips this entirely. Absence never retires — this is a POSITIVE, versioned signal only.
     */
    private fun maybeRetireAccountLeaf() {
        if (core.seedless) return                                   // primary-only op (holds the seed)
        if (cryptoPrefs.getBoolean("accountLeafRetired", false)) return
        if (!DeviceRosterManager.isEnabled()) return                // no legacy multi-device roster to shrink
        // Already device-only (a prior launch retired it, or register_device emitted it) — record + done.
        if (runCatching { social.accountLeafRetired() }.getOrDefault(false)) {
            cryptoPrefs.edit().putBoolean("accountLeafRetired", true).apply(); return
        }
        // Gated + idempotent: returns false until the fleet is device-capable — retry on the next launch.
        if (runCatching { social.retireAccountLeaf() }.getOrDefault(false)) {
            cryptoPrefs.edit().putBoolean("accountLeafRetired", true).apply()
            // Rebroadcast the device-only (higher-version) roster wire so peers learn the retirement. The
            // sync loop reads myDeviceRosterWire() fresh each pass; also kick a relay publish once started.
            scope.launch { runCatching { publishDeviceRoster() } }
        }
    }

    /** Start the iroh node and begin syncing. Safe to call repeatedly. */
    fun start() {
        // Posts still being made ready when Haven was last closed. On screen, they get their notification back too.
        if (isForeground) PostOutbox.opened(appContext) else PostOutbox.resume()
        // haven_no_net: this was the ONLY thing the flag ever gated, and only in demo mode. It is
        // now the least of it — every lane below refuses on its own — but the node still must not
        // bind, and the sync/poll heartbeats this arms still must not be scheduled.
        if (HavenOffline.enabled) return
        // Claimed atomically: start() is entered from main (RootScreen) AND the engine-boot thread
        // (ConnectionService), and `node` is only assigned once the async bind finishes — a check of
        // `node` alone let both callers through to bind two nodes.
        synchronized(nodeStartLock) {
            if (node != null || nodeStarting) return
            nodeStarting = true
        }
        bumpActivity()   // seed activity NOW so launch starts at tight cadence (idle=huge would else max-back-off)
        // DIAGNOSTIC: capture iroh/noq connection-level logs to filesDir/iroh-trace.log BEFORE the node starts.
        runCatching { uniffi.haven_ffi.initLogging(appContext.filesDir.path) }
        scope.launch {
            try {
                // Fabric before bind: prefs may already know circle DERP from a prior session.
                // apply_derp_urls is process-wide and only affects this HavenNode if set before start
                // (iroh RelayMap is construct-time).
                refreshHavenFabric()
                // TRANSPORT = per-DEVICE seed → unique per-device relay/node id (never the account id). The
                // self-connect leak is defended at the haven-net core (Node refuses to dial our own node id).
                node = try {
                    HavenNode.start(DeviceKeyStore.deviceAccount().secretSeed(), this@HavenNet)
                } finally {
                    synchronized(nodeStartLock) { nodeStarting = false }
                }
                fabricBoundUrls = activeFabricUrls()
                withContext(Dispatchers.Main) { started.value = true }
                Log.i(TAG, "node started: ${node?.nodeIdHex()}")
                publishAccountDevices()   // account id -> my device ids, so contacts can dial me relay-free
                runCatching { FcmPush.sync(appContext) }   // optional FCM wake-up: no-op unless opted in + configured
                watchNetworkPath()        // path change → re-open iroh dial gates once
                // Matrix QA: dump our public identity so Scripts/qa-exchange-bundles.sh can seed iOS,
                // and ingest qa-peer-bundle.bin if the driver staged a sim peer (HTTP-mailbox stub path
                // where HELLO cannot dial). Without mutual addContactBundle reverse media never opens.
                runCatching {
                    val b = social.myBundle()
                    if (b.isNotEmpty()) {
                        java.io.File(appContext.filesDir, "qa-my-bundle.bin").writeBytes(b)
                        val name = ProfileStore.get(appContext).displayName.ifBlank { "EmuPeer" }
                        java.io.File(appContext.filesDir, "qa-my-name.txt").writeText(name)
                        Log.i("HavenQA", "qa-my-bundle written bytes=${b.size} name=$name account=${social.myNodeHex().take(12)}")
                    }
                }
                runCatching { ingestQaPeerBundle() }
                // REACHABILITY PROBE: dump this node's ticket (published addrs + DERP relay url) so we can SEE
                // whether the Android node has an internet-reachable path — the same probe as the Mac. If the
                // Nokia has a DERP url and the Mac has a DERP url, they SHOULD reach each other; a timeout then
                // is a code path difference, not the network. Pull: adb shell run-as ... cat files/node-ticket.txt
                scope.launch {
                    for (d in listOf(0L, 3000L, 8000L, 20000L)) {
                        delay(d)
                        val t = runCatching { node?.ticket() }.getOrNull() ?: ""
                        val rep = "nodeId=${node?.nodeIdHex()}\naccount=${runCatching { social.myNodeHex() }.getOrNull()}\nticketLen=${t.length}\nticket=$t\n"
                        runCatching { java.io.File(appContext.filesDir, "node-ticket.txt").writeText(rep) }
                        Log.i("MediaSync", "node TICKET len=${t.length}")
                    }
                }
                syncWithContacts()
                pollMailbox()
                requestMissingMedia()   // back-fill media for posts already in the feed
                drainPersistedBackups() // finish any of MY media uploads killed mid-flight last session
                releaseWatchablePosts() // a video that finished uploading while Haven was closed
                runCatching { publishDeviceRoster() } // authorize this device on HTTP mailbox relays
            } catch (e: Throwable) {
                synchronized(nodeStartLock) { nodeStarting = false }   // a failed start may be retried
                Log.e(TAG, "node start failed", e)
            }
        }
        startMailboxLoop()
    }

    /** Network path changed (Wi-Fi ↔ cellular, new network): failures on the OLD path say nothing
     *  about the new one, so re-open every iroh dial gate once (strike counts kept — a genuinely dead
     *  peer goes straight back to its cooldown) and poll now. iOS `noteNetworkPathChanged` parity. */
    @Volatile private var lastNetworkHandle = 0L
    private var pathWatchRegistered = false
    private fun watchNetworkPath() {
        if (pathWatchRegistered) return
        pathWatchRegistered = true
        val cm = appContext.getSystemService(android.net.ConnectivityManager::class.java) ?: return
        runCatching {
            cm.registerDefaultNetworkCallback(object : android.net.ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: android.net.Network) {
                    val h = network.networkHandle
                    val prev = lastNetworkHandle
                    lastNetworkHandle = h
                    if (prev == 0L || prev == h) return   // the initial report, or the same network
                    val reopened = runCatching { node?.forgiveAllDials() }.getOrNull()
                    Log.i(TAG, "network path changed — re-opened ${reopened ?: 0u} dial gate(s)")
                    // What failed on the old network says nothing about this one.
                    httpUrlBad.clear()
                    pollMailboxNow()
                }
            })
        }.onFailure { Log.w(TAG, "network path watch unavailable", it) }
    }

    // Adaptive sync cadence (device-heat control). The loop keeps a cheap 10s heartbeat, but the
    // EXPENSIVE work (contact hello+roster fan-out, relay re-announce, mailbox poll, mesh dials) only
    // runs when it's DUE. When the app is idle — foregrounded but nothing arriving/authored — the
    // due-interval STRETCHES, so an idle phone isn't blasting hello+roster to every contact every tick
    // (the main heat source). Any real activity (foreground, an authored post, an arriving message, a
    // nearby peer connecting) resets it to the tight base cadence, and pushes still wake the app for
    // immediacy either way. Parity with iOS FeedStore (build 178): sync base 20s, poll base 30s.
    @Volatile private var lastActivityMs = 0L
    @Volatile private var nextSyncDueMs = 0L
    @Volatile private var nextPollDueMs = 0L
    /**
     * Base cadence stretched by idle time, thermal pressure, and super data saver
     * (iOS FeedStore.adaptiveInterval parity).
     */
    private fun adaptiveInterval(base: Long): Long {
        val idle = System.currentTimeMillis() - lastActivityMs
        // Thermal: PowerManager.getCurrentThermalStatus (API 29+)
        val thermal: Int? = if (android.os.Build.VERSION.SDK_INT >= 29) {
            (appContext.getSystemService(android.content.Context.POWER_SERVICE) as? android.os.PowerManager)?.currentThermalStatus
        } else null
        val saver = runCatching { ProfileStore.get(appContext).dataSaverActive }.getOrDefault(false)
        return base * PollCadence.multiplier(idle, thermal, saver)
    }
    /**
     * How long until the next MAILBOX poll — deliberately not [adaptiveInterval].
     *
     * Both buckets shared one stretch, and that conflates two very different costs. The SYNC bucket
     * is a fan-out (hello + roster to every contact, relay re-announce, mesh dials) — the radio
     * traffic that cooks phones, and it should keep stretching hard. The POLL bucket is one LIST of
     * our own mailbox: cheap, and the only thing that makes a post a relay already holds actually
     * appear on this device. Stretching it while the user is watching the screen buys almost no
     * battery and costs exactly the latency people notice. Capped at 2× base while foregrounded;
     * backgrounded, the full stretch stands, because then nobody is waiting and push wakes us.
     * iOS parity (FeedStore.mailboxPollInterval).
     */
    private fun mailboxPollInterval(base: Long): Long =
        PollCadence.mailboxInterval(adaptiveInterval(base), base, isForeground)

    /** Mark "something is happening" → snap both timers back to their tight base cadence immediately. */
    fun bumpActivity() {
        lastActivityMs = System.currentTimeMillis()
        nextSyncDueMs = 0
        nextPollDueMs = 0
    }
    /** Back on screen after a wake: whatever a background sync (FCM wake, worker) ingested may have
     *  moved state while nothing was composed. One re-read of the feed + circle caches and a debounced
     *  activity pull, so the visible screen shows it now instead of after a tab hop. Cheap: the
     *  version bumps are state writes, the activity pull is already debounced and change-guarded. */
    fun refreshVisibleViews() {
        if (!::social.isInitialized || !started.value) return
        bumpCircles()   // re-reads circlesCache, then bumps circlesVersion
        scope.launch(Dispatchers.Main) { feedVersion.value++ }
        ActivityStore.poke(social)
    }
    /** Mark "a user is actively LOOKING" without forcing any work: the idle stretch resets, and
     *  an already-stretched due time is clamped down to the tight base — so the next pass runs at
     *  real active cadence, but nothing runs early. QA `dump` uses this (docs/QA.md "qa-cmd v2"):
     *  a reader's convergence is measured at the poll an active user would actually get, so
     *  forcing one here would fake the measured latency. */
    fun markUserActive() {
        lastActivityMs = System.currentTimeMillis()
        val now = lastActivityMs
        nextSyncDueMs = minOf(nextSyncDueMs, now + adaptiveInterval(20_000))
        nextPollDueMs = minOf(nextPollDueMs, now + mailboxPollInterval(30_000))
    }
    /** Author-side nudge: run a mailbox poll NOW instead of at the next due heartbeat, so a
     *  just-authored burst uploads/fans out (mesh + multi-device self-sync ride pollMailbox)
     *  immediately. Coalesces — an in-flight nudge absorbs the burst — and the pass counts as
     *  the due poll so the heartbeat doesn't immediately repeat it. */
    @Volatile private var pollNowJob: Job? = null
    fun pollMailboxNow() {
        if (HavenOffline.enabled) return   // haven_no_net — see `start`
        if (!ready) return
        if (pollNowJob?.isActive == true) return
        pollNowJob = scope.launch {
            nextPollDueMs = System.currentTimeMillis() + mailboxPollInterval(30_000)
            runCatching { pollMailbox() }
        }
    }

    /** Adaptive-cadence loop: 10s heartbeat, expensive work only when due so an idle phone stays cool. */
    private var loopStarted = false
    private fun startMailboxLoop() {
        if (loopStarted) return
        loopStarted = true
        // Fast live-call lane (2s) for invite/accept/sdp when iroh dial is down.
        scope.launch {
            while (true) {
                delay(2_000)
                if (!ready) continue
                runCatching { pollLiveCallFrames() }
                // Same cadence as the call lane: notice a call whose peers are all gone and end it,
                // or a lost hangup leaves the device permanently "in a call" and unable to ring.
                runCatching { CallManager.noticeStuckCall() }
            }
        }
        scope.launch {
            while (true) {
                delay(10_000)
                val nowMs = System.currentTimeMillis()
                runCatching { releaseWatchablePosts() }   // costs nothing while no post is held
                // Sync bucket (base 20s): greet contacts (Hello keeps connections warm; full history
                // re-send + own-media relay backfill are throttled internally), re-announce our relay so
                // peers that weren't connected at relay start still learn it (iOS reannounceOwnRelay
                // parity), retry any incomplete media transfer (pull from relay AND re-request from
                // peers), push own media to nearby siblings, and GC relays inactive + unseen > 7 days.
                // This fan-out is the primary heat source, so it backs off hardest when idle.
                if (nowMs >= nextSyncDueMs) {
                    nextSyncDueMs = nowMs + adaptiveInterval(20_000)
                    runCatching { syncWithContacts() }
                    runCatching { requestMissingMedia() }
                    runCatching { pushOwnMediaNearby() }
                    runCatching { purgeStaleRelays() }
                    runCatching { maybeWeeklyMediaSweep() }   // orphaned media blobs (at most once a week)
                    runCatching { enforceLocalLimits() }      // age/size caps (throttled ~10 min)
                    runCatching { friendInviteTick() }        // offline friend invites (no-op when idle)
                }
                // Poll bucket (base 30s): pull the circle relay/mailbox so posts arrive even when peers
                // aren't both online (pollMailbox also drives mesh + multi-device self-sync internally).
                if (nowMs >= nextPollDueMs) {
                    nextPollDueMs = nowMs + mailboxPollInterval(30_000)
                    runCatching { pollMailbox() }
                }
            }
        }
    }


    // ═══ Offline friend invites (docs/OFFLINE-FRIEND-INVITES.md) — iOS/desktop parity ═══════════
    //
    // Persisted as JSON in the shared prefs. Inviter: inviteUri() rides a `?t=` ticket; the sync
    // bucket polls haven/invite/<my-acct>/ on my relays, opens every request answering one of my
    // links, and feeds it through handleHello — the normal approval prompt. approve() parks the reply
    // hello under that friend's grant key; the link stays good for the next friend. Acceptor:
    // connectByLink persists a ticketed acceptance; the tick parks my hello in my own SLOT on the
    // INVITER's relays (retried until landed, repeated weekly), polls the grant, ingests it, and
    // adopts the ticket relays so standard mailbox sync carries everything else.

    private data class IssuedInvite(val ticket: String, val issuedAt: Long, var consumedAt: Long,
                                    val guests: MutableList<InviteSlots.Guest> = java.util.concurrent.CopyOnWriteArrayList())
    private data class AcceptedInvite(val ticket: String, val acceptedAt: Long, var dropLanded: Boolean, var granted: Boolean,
                                      var slot: String = "", var landedAt: Long = 0, var shared: Boolean = false, var sealed: Boolean = false)
    private val issuedInvites = mutableListOf<IssuedInvite>()
    private val acceptedInvites = mutableListOf<AcceptedInvite>()
    private var invitesLoaded = false
    private var inviteTickRunning = false

    private fun inviteNow() = System.currentTimeMillis() / 1000
    private fun inviteLive(issuedAt: Long) = inviteNow() - issuedAt <= uniffi.haven_ffi.friendInviteDefaultTtlSecs().toLong()

    private fun loadInvites() {
        if (invitesLoaded) return
        invitesLoaded = true
        runCatching {
            org.json.JSONArray(prefs.getString("friendInvites.issued", "[]") ?: "[]").let { arr ->
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    val inv = IssuedInvite(o.getString("t"), o.getLong("ia"), o.optLong("ca", 0))
                    o.optJSONArray("gs")?.let { g -> for (j in 0 until g.length()) inv.guests.add(InviteSlots.guestFrom(g.getJSONObject(j))) }
                    // Saved by a version whose links held one request: it sits at the link's shared key.
                    val old = o.optString("ah", "")
                    if (old.isNotEmpty() && inv.consumedAt == 0L && inv.guests.isEmpty()) inv.guests.add(InviteSlots.Guest("", old.lowercase(), inviteNow(), 0))
                    issuedInvites.add(inv)
                }
            }
        }
        runCatching {
            org.json.JSONArray(prefs.getString("friendInvites.accepted", "[]") ?: "[]").let { arr ->
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    acceptedInvites.add(AcceptedInvite(o.getString("t"), o.getLong("aa"), o.optBoolean("dl", false), o.optBoolean("g", false),
                        o.optString("s", ""), o.optLong("la", 0), o.optBoolean("sh", false), o.optBoolean("se", false)))
                }
            }
        }
    }

    private fun saveInvites() {
        val iss = org.json.JSONArray()
        for (i in issuedInvites) iss.put(org.json.JSONObject().put("t", i.ticket).put("ia", i.issuedAt).put("ca", i.consumedAt)
            .put("gs", org.json.JSONArray().also { g -> i.guests.forEach { x -> g.put(x.toJson()) } }))
        val acc = org.json.JSONArray()
        for (a in acceptedInvites) acc.put(org.json.JSONObject().put("t", a.ticket).put("aa", a.acceptedAt).put("dl", a.dropLanded).put("g", a.granted)
            .put("s", a.slot).put("la", a.landedAt).put("sh", a.shared).put("se", a.sealed))
        prefs.edit().putString("friendInvites.issued", iss.toString()).putString("friendInvites.accepted", acc.toString()).apply()
    }

    private fun pruneInvites() {
        loadInvites()
        issuedInvites.removeAll { it.consumedAt == 0L && !InviteSlots.keepLink(it.issuedAt, it.guests, inviteNow()) }
        while (issuedInvites.count { it.consumedAt == 0L } > 16) {
            val idx = issuedInvites.indexOfFirst { it.consumedAt == 0L }
            if (idx < 0) break
            issuedInvites.removeAt(idx)
        }
        // Completed acceptances linger a day (parity with Apple): a re-scan of the same ticket
        // de-dups instead of parking a fresh drop for a friendship that already exists.
        val grantedLinger = 24L * 3600L
        acceptedInvites.removeAll { (it.granted && inviteNow() - it.acceptedAt > grantedLinger) || inviteNow() - it.acceptedAt > InviteSlots.ASK_SECS }
    }

    /** The `?t=` value for the share link: newest live ticket, minted on demand; null without relays. */
    private fun friendInviteLinkValue(): String? {
        pruneInvites()
        val relays = allActiveRelayHexes().filter { !it.startsWith("s3:") }
        issuedInvites.lastOrNull { it.consumedAt == 0L && inviteLive(it.issuedAt) }?.takeIf { inv ->
            // A link naming only relays I no longer use would send every answer where I never look.
            relays.isEmpty() || runCatching { uniffi.haven_ffi.friendTicketParse(inv.ticket) }.getOrNull()
                ?.relays?.any { r -> relays.any { it.equals(r, ignoreCase = true) } } == true
        }?.let {
            return it.ticket.removePrefix("haven-friend:").takeIf { v -> v != it.ticket }
        }
        if (relays.isEmpty()) { Log.i(TAG, "friend-invite: mint skipped — no relays"); return null }
        val bundle = runCatching { social.myBundle() }.getOrNull() ?: return null
        val hints = buildList {
            add(core.nodeIdHex)
            addAll(runCatching { social.deviceNodeIdsFor(social.myNodeHex()) }.getOrDefault(emptyList()))
        }.filter { it.length == 64 }.distinctBy { it.lowercase() }.take(4)
            .mapNotNull { h -> runCatching { h.chunked(2).map { it.toInt(16).toByte() }.toByteArray() }.getOrNull() }
        val t = runCatching {
            uniffi.haven_ffi.friendInviteIssue(bundle, inviteNow().toULong(), relays, hints)
        }.getOrNull() ?: return null
        val text = runCatching { uniffi.haven_ffi.friendTicketEncode(t) }.getOrNull() ?: return null
        issuedInvites.add(IssuedInvite(text, inviteNow(), 0))
        saveInvites()
        Log.i(TAG, "friend-invite: minted ticket (relays=${relays.size})")
        return text.removePrefix("haven-friend:")
    }

    /** Append the ticket to an invite link (after the `?d=` hints, before the `#` fragment). */
    private fun friendInviteEmbed(link: String): String {
        val t = friendInviteLinkValue() ?: return link
        beginFirstContactFastPoll(180_000)   // the link is being shown: someone may accept any second
        return HavenKeys.embedInviteTicket(link, t)
    }

    private fun friendInviteExtract(link: String): String? = HavenKeys.extractInviteTicket(link)

    private fun friendInviteAccept(linkValue: String) {
        loadInvites()
        val t = runCatching { uniffi.haven_ffi.friendTicketParse("haven-friend:" + linkValue) }.getOrNull() ?: return
        val text = runCatching { uniffi.haven_ffi.friendTicketEncode(t) }.getOrNull() ?: return
        if (acceptedInvites.any { it.ticket == text }) return
        acceptedInvites.add(AcceptedInvite(text, inviteNow(), dropLanded = false, granted = false,
            slot = bytesToHex(uniffi.haven_ffi.friendInviteNewSlot())))
        saveInvites()
        Log.i(TAG, "friend-invite: accepted ticket (relays=${t.relays.size})")
        // Poll the inviter's relays from the START, in the default circle (where their hello, key
        // commit and first posts land) — waiting for the grant, or their frame-19 announce, left a
        // new friend's content sitting on a relay nobody here was reading. Light adoption only: the
        // full adoptRelay (backfill + announce to every circle) still runs at grant time.
        adoptInviteRelaysLight(t.relays)
        val inviter = bytesToHex(t.accountId)
        // …and expect them to refuse us until the inviter approves + enrolls us: every ticket relay
        // (not only newly-added ones) and the inviter's own node when it is one of our relays.
        val known = relayNodes.values.flatten() + listOf(defaultRelayHex)
        synchronized(pendingEnrollment) {
            val now = System.currentTimeMillis()
            PendingEnrollment.relaysToTrack(t.relays, inviter, known).forEach { pendingEnrollment.noteAdopted(it, now) }
        }
        clearRosterPullBackoff(inviter)
        forgiveDials(inviter, t.deviceHints.map { bytesToHex(it) })
        beginFirstContactFastPoll()
        scope.launch { friendInviteTick() }
        pollMailboxNow()
    }

    /** Associate ticket relays with the DEFAULT circle (and record entries) without the heavyweight
     *  adoptRelay backfill. Never resurrects a relay the user deleted. */
    private fun adoptInviteRelaysLight(relays: List<String>) {
        var changed = false
        val list = relayNodes.getOrPut(DEFAULT_CIRCLE) { RelayNodeMap.newList() }
        for (raw in relays) {
            val hex = raw.trim().lowercase()
            if (hex.length != 64 || relayForgottenAtMs(hex) > 0L) continue
            ensureRelayEntry(hex, activate = true)
            if (!list.contains(hex)) { list.add(hex); changed = true }
        }
        if (changed) {
            saveRelayNodes()
            clearRosterPullBackoff(null)   // a new relay may hold the rosters we couldn't find
        }
    }

    // ---- First-contact fast poll -------------------------------------------------------------
    // While a handshake is in flight (ticket accepted awaiting its grant, drop just opened, request
    // just approved, link just shown) poll every ~7s for a couple of minutes instead of the 30-90s
    // adaptive cadence: each leg of the offline handshake is a relay round trip the OTHER side only
    // sees on its next poll. Bounded: the window only extends on a new handshake event.
    @Volatile private var fastPollUntilMs = 0L
    @Volatile private var fastPollJob: Job? = null
    fun beginFirstContactFastPoll(windowMs: Long = 120_000) {
        if (HavenOffline.enabled) return
        fastPollUntilMs = maxOf(fastPollUntilMs, System.currentTimeMillis() + windowMs)
        if (fastPollJob?.isActive == true) return
        Log.i(TAG, "friend-invite: first-contact fast poll on (${windowMs / 1000}s)")
        fastPollJob = scope.launch {
            while (System.currentTimeMillis() < fastPollUntilMs) {
                delay(7_000)
                pollMailboxNow()                       // coalesces with an in-flight poll
                runCatching { friendInviteTick() }     // single-flight; the handshake legs themselves
            }
        }
    }

    /** Run [op] over [items] with at most [limit] in flight; results in INPUT order. One dead relay's
     *  timeout then overlaps the others instead of delaying every relay behind it. */
    private suspend fun <I, T> boundedFanOut(items: List<I>, limit: Int = 6, op: suspend (I) -> T): List<T> =
        coroutineScope {
            val sem = Semaphore(maxOf(1, limit))
            items.map { item -> async { sem.withPermit { op(item) } } }.awaitAll()
        }

    /** Fresh evidence a peer is reachable NOW (friend added / approved, a hello from them): clear the
     *  iroh dial backoff on every id we'd dial them on (iOS `forgiveDials` parity). */
    private fun forgiveDials(accountHex: String, extra: List<String> = emptyList()) {
        val n = node ?: return
        val acct = accountHex.lowercase()
        val ids = LinkedHashSet<String>()
        ids.add(acct)
        runCatching { social.deviceNodeIdsFor(acct) }.getOrNull()?.forEach { ids.add(it.lowercase()) }
        deviceHintsFor(acct).forEach { ids.add(it.lowercase()) }
        extra.forEach { ids.add(it.lowercase()) }
        val mine = setOf(accountNodeHex.lowercase(), n.nodeIdHex().lowercase())
        for (id in ids) if (id.length == 64 && id !in mine) runCatching { n.forgiveDial(id) }
    }

    /** One pass of every pending invite duty — sync bucket; cheap no-op when idle. Single-flight. */
    private suspend fun friendInviteTick() {
        if (inviteTickRunning) return
        inviteTickRunning = true
        try {
            pruneInvites()
            friendInviteWriteDrops()
            friendInvitePollGrants()
            friendInvitePollDrops()
        } finally {
            inviteTickRunning = false
        }
    }

    private fun slotBytes(hex: String): ByteArray =
        if (hex.length == 64) runCatching { hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray() }.getOrDefault(ByteArray(0))
        else ByteArray(0)

    private fun inviteRelays(): List<String> = allActiveRelayHexes().filter { !it.startsWith("s3:") }

    private suspend fun invitePut(relay: String, key: String, blob: ByteArray): Boolean {
        val c = relayClientFor(relay) ?: return false
        return runCatching { c.put(key, blob) }.isSuccess
    }

    private suspend fun inviteGet(relays: List<String>, key: String): List<ByteArray> =
        boundedFanOut(relays) { relay ->
            val c = relayClientFor(relay) ?: return@boundedFanOut null
            runCatching { c.get(key = key) }.getOrNull()?.takeIf { it.isNotEmpty() }
        }.filterNotNull()

    /** Park my request in my own slot on the inviter's relays, and again every week until they answer. */
    private suspend fun friendInviteWriteDrops() {
        for (a in acceptedInvites.filter { InviteSlots.dueToSend(it.granted, it.dropLanded, it.landedAt, it.sealed, inviteNow()) }) {
            val t = runCatching { uniffi.haven_ffi.friendTicketParse(a.ticket) }.getOrNull() ?: continue
            val inviter = bytesToHex(t.accountId)
            // I have since removed or blocked them: take the request back instead of repeating it.
            if (isRemovedFromCircle(DEFAULT_CIRCLE, inviter) || blocked.any { it.equals(inviter, ignoreCase = true) }) {
                friendInviteClearSlot(t, a.slot)
                acceptedInvites.remove(a); saveInvites()
                continue
            }
            val hello = inviteHello() ?: continue
            // A request sent before slots existed gets one now. Saved before it leaves — a re-send
            // must reuse it.
            if (a.slot.isEmpty()) {
                a.shared = a.shared || a.dropLanded
                a.slot = bytesToHex(uniffi.haven_ffi.friendInviteNewSlot())
                saveInvites()
            }
            val expires = uniffi.haven_ffi.friendInviteBlobExpires(inviteNow().toULong())
            val slot = slotBytes(a.slot)
            val key = runCatching { uniffi.haven_ffi.friendInviteDropKey(uniffi.haven_ffi.friendInviteSlotTicket(t, slot)) }.getOrNull() ?: continue
            val blob = runCatching { uniffi.haven_ffi.friendInviteBuildSlotDrop(t, slot, expires, hello) }.getOrNull() ?: continue
            val tidyShared = a.shared
            val results = boundedFanOut(t.relays) { relay ->
                if (!invitePut(relay, key, blob)) return@boundedFanOut false
                Log.i(TAG, "friend-invite: drop landed on ${relay.take(8)}")
                // What an earlier version of this app left at the shared key goes, now that this is here.
                if (tidyShared) friendInviteEmptyShared(t, listOf(relay), nodeIdHex)
                true
            }
            if (results.any { it }) {
                a.dropLanded = true; a.landedAt = inviteNow(); a.sealed = true
                saveInvites()
                // Wake the inviter (silent): their next poll opens the drop and shows the prompt now.
                pushWake(inviter, null, null, silent = true)
            }
        }
    }

    /** Empty the link's shared key where it still holds [sender]'s request — never somebody else's. */
    private suspend fun friendInviteEmptyShared(t: uniffi.haven_ffi.FriendTicketFfi, relays: List<String>, sender: String) {
        runCatching {
            val now = inviteNow().toULong()
            val key = uniffi.haven_ffi.friendInviteDropKey(t)
            val empty = uniffi.haven_ffi.friendInviteBuildDrop(t, now + 3600uL, ByteArray(0))
            val theirs = { blob: ByteArray ->
                runCatching { uniffi.haven_ffi.friendInviteOpenDrop(t, blob, now) }.getOrNull()
                    ?.let { helloSenderHex(it) }?.equals(sender, ignoreCase = true) == true
            }
            relayHost?.let { h -> if (h.localGet(key)?.let(theirs) == true) h.localPut(key, empty) }
            boundedFanOut(relays) { relay -> if (inviteGet(listOf(relay), key).any(theirs)) invitePut(relay, key, empty) }
        }
    }

    /** Nothing is lost when this person's request leaves the relay: it is kept here, or needs no answer. */
    private fun requestSettledHere(hex: String): Boolean =
        pending.any { it.idHex.equals(hex, ignoreCase = true) } || contacts.any { it.idHex.equals(hex, ignoreCase = true) } ||
            blocked.any { it.equals(hex, ignoreCase = true) } || requestIgnored(hex)

    /** Empty my slot on their relays (request answered or taken back): nothing about me stays there,
     *  and the relay's hourly sweep frees the room. Best effort — both blobs expire anyway. */
    private suspend fun friendInviteClearSlot(t: uniffi.haven_ffi.FriendTicketFfi, slotHex: String) {
        val slot = slotBytes(slotHex)
        if (slot.isEmpty()) return
        runCatching {
            val mine = uniffi.haven_ffi.friendInviteSlotTicket(t, slot)
            val soon = (inviteNow() + 3600).toULong()
            val drop = uniffi.haven_ffi.friendInviteBuildSlotDrop(t, slot, soon, ByteArray(0))
            val grant = uniffi.haven_ffi.friendInviteBuildGrant(mine, soon, ByteArray(0))
            val dropKey = uniffi.haven_ffi.friendInviteDropKey(mine); val grantKey = uniffi.haven_ffi.friendInviteGrantKey(mine)
            boundedFanOut(t.relays) { relay ->
                invitePut(relay, dropKey, drop)
                if (inviteGet(listOf(relay), grantKey).isNotEmpty()) invitePut(relay, grantKey, grant)
            }
        }
    }

    private suspend fun friendInvitePollGrants() {
        for (a in acceptedInvites.filter { it.dropLanded && !it.granted }) {
            val t = runCatching { uniffi.haven_ffi.friendTicketParse(a.ticket) }.getOrNull() ?: continue
            val inviter = bytesToHex(t.accountId)
            // My slot's answer; the shared key's only when my own request is the one standing there.
            val asks = buildList {
                val slot = slotBytes(a.slot)
                if (slot.isNotEmpty()) runCatching { uniffi.haven_ffi.friendInviteSlotTicket(t, slot) }.getOrNull()?.let { add(it) }
                if (a.shared || slot.isEmpty()) add(t)
            }
            var hello: ByteArray? = null
            for (ask in asks) {
                val key = runCatching { uniffi.haven_ffi.friendInviteGrantKey(ask) }.getOrNull() ?: continue
                hello = inviteGet(t.relays, key).firstNotNullOfOrNull { blob ->
                    runCatching { uniffi.haven_ffi.friendInviteOpenGrant(ask, blob, inviteNow().toULong()) }.getOrNull()
                        // Whoever holds the link could write to the shared key: the answer must carry the
                        // very identity the link promised.
                        ?.takeIf { h -> helloBundle(h)?.let { b -> runCatching { uniffi.haven_ffi.friendTicketMatches(t, b) }.getOrDefault(false) } == true }
                }
                if (hello != null) break
            }
            val body = hello ?: continue
            Log.i(TAG, "friend-invite: grant received — completing friendship")
            // `initiated` lapses after 48 hours; the ticket says again whom I asked, or an approval that
            // took longer would come up as a request from THEM.
            if (initiated[inviter] == null && contacts.none { it.idHex.equals(inviter, ignoreCase = true) }) {
                initiated[inviter] = bytesToHex(t.verification)
                initiatedAt[inviter] = System.currentTimeMillis()
            }
            handleHello(body, viaNearby = false, senderDevice = null)
            // The inviter's relays belong to the circle the friendship lives in (the default circle) —
            // NOT to every circle I have. adoptRelay() adds a relay to ALL circles, enrolls them on it
            // and backfills their history: a friend invite put every PRIVATE circle on the inviter's
            // relay. Same scope as iOS `adoptFriendInviteRelays`.
            adoptInviteRelaysLight(t.relays)
            scope.launch { backfillMailbox(DEFAULT_CIRCLE) }
            a.granted = true
            saveInvites()
            friendInviteClearSlot(t, a.slot)
            // The inviter approved and enrolled us on their relays: retry what they refused now.
            triggerPendingEnrollment(t.relays, "grant")
            clearRosterPullBackoff(inviter)
            forgiveDials(inviter)
            bumpActivity()
            beginFirstContactFastPoll()
            runCatching { syncWithContacts() }
            pollMailboxNow()
        }
    }

    /** Blobs under my invite prefix that answer none of the links THIS device made (another of my
     *  devices made them, or they are junk): not fetched again while the app runs. */
    private val foreignInviteKeys = java.util.Collections.synchronizedSet(HashSet<String>())
    /** Relay key → when it was last looked at again although its request is settled. */
    private val inviteCheckedAt = java.util.concurrent.ConcurrentHashMap<String, Long>()

    private fun inviteDropKey(ticket: String, slotHex: String): String? = runCatching {
        uniffi.haven_ffi.friendInviteDropKey(uniffi.haven_ffi.friendInviteSlotTicket(uniffi.haven_ffi.friendTicketParse(ticket), slotBytes(slotHex)))
    }.getOrNull()

    private suspend fun friendInvitePollDrops() {
        // Newest link first: it is the one being shared.
        val links = issuedInvites.filter { it.consumedAt == 0L && InviteSlots.readable(it.issuedAt, inviteNow()) }.reversed()
        if (links.isEmpty()) return
        val myAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase() ?: return
        if (myAcct.length != 64) return
        val prefix = "haven/invite/$myAcct/"
        val keys = sortedSetOf<String>()
        runCatching { relayHost?.localList(prefix)?.let { keys.addAll(it) } }
        val relays = inviteRelays()
        boundedFanOut(relays) { relay ->
            val c = relayClientFor(relay) ?: return@boundedFanOut null
            runCatching { c.list(prefix) }.getOrNull()
        }.forEach { it?.let { l -> keys.addAll(l) } }
        keys.removeAll { it.endsWith(".grant") || it in foreignInviteKeys }
        if (keys.isEmpty()) return
        val tickets = links.map { it.ticket }
        for (key in keys) {
            val sharedOf = links.firstOrNull { inviteDropKey(it.ticket, "") == key }
            val known = links.firstNotNullOfOrNull { l -> l.guests.firstOrNull { it.slot.isNotEmpty() && inviteDropKey(l.ticket, it.slot) == key } }
            val recheck = InviteSlots.recheckAfter(sharedOf?.guests, known) { hex -> pending.any { it.idHex.equals(hex, ignoreCase = true) } }
            if (recheck < 0) continue   // still waiting for my answer on screen
            if (recheck > 0) {
                if (inviteNow() - (inviteCheckedAt[key] ?: 0L) < recheck) continue
                inviteCheckedAt[key] = inviteNow()
            }
            val blob = runCatching { relayHost?.localGet(key) }.getOrNull()?.takeIf { it.isNotEmpty() }
                ?: inviteGet(relays, key).firstOrNull() ?: continue
            val a = runCatching { social.friendInviteOpenAnswer(tickets, key, blob, inviteNow().toULong()) }.getOrNull()
            if (a == null) {
                if (sharedOf == null && known == null && foreignInviteKeys.size < 4096) foreignInviteKeys.add(key)
                continue
            }
            // An emptied slot (answered and collected, or taken back) carries no hello.
            val acceptor = helloSenderHex(a.payload)?.lowercase() ?: continue
            if (acceptor == myAcct) continue
            val link = links[a.ticketIndex.toInt()]
            friendInviteAnswered(link, bytesToHex(a.slot), acceptor, a.payload)
            // A friend on an older Haven left this at the link's shared key. It has been read, and is
            // kept here if it needs an answer: free the place, for the next one too.
            if (sharedOf != null && requestSettledHere(acceptor)) {
                runCatching { uniffi.haven_ffi.friendTicketParse(link.ticket) }.getOrNull()?.let { friendInviteEmptyShared(it, relays, acceptor) }
            }
        }
    }

    /** Somebody answered one of my links: put their request on screen, or — when we are friends
     *  already — answer it without asking. */
    private suspend fun friendInviteAnswered(link: IssuedInvite, slot: String, acceptor: String, hello: ByteArray) {
        if (blocked.any { it.equals(acceptor, ignoreCase = true) }) return
        var guest = link.guests.firstOrNull { it.slot == slot && it.acceptorHex == acceptor }
        if (guest == null) {
            if (link.guests.size >= InviteSlots.MAX_GUESTS) {
                val old = InviteSlots.roomFrom(link.guests, inviteNow())
                if (old < 0) return
                link.guests.removeAt(old)
            }
            guest = InviteSlots.Guest(slot, acceptor, inviteNow(), 0).also { link.guests.add(it) }
            saveInvites()
        }
        val removed = isRemovedFromCircle(DEFAULT_CIRCLE, acceptor)
        val friend = !removed && contacts.any { it.idHex.equals(acceptor, ignoreCase = true) }
        if (guest.grantedAt != 0L) {
            // Approved before. Still friends: put the answer back where they can collect it. Removed
            // since: the old request is spent, and asking again takes a new one.
            if (friend) friendInviteGrant(acceptor, again = true)
            return
        }
        if (requestIgnored(acceptor)) {
            // A link I made AFTER ignoring them is a fresh start.
            if (link.issuedAt <= (ignoredRequests[acceptor] ?: 0L)) return
            ignoredRequests.remove(acceptor); saveFriendRequests()
        }
        Log.i(TAG, "friend-invite: acceptance drop opened (from ${acceptor.take(8)}) — surfacing prompt")
        beginFirstContactFastPoll()   // the acceptor is likely still looking at their screen
        handleHello(hello, viaNearby = false, senderDevice = null)
        // Friends already (we added each other): no approval tap is coming, so answer now.
        if (friend) friendInviteNoteApproved(acceptor)
    }

    /** The user approved (or we were friends already): write the answer for every link they used. */
    private suspend fun friendInviteNoteApproved(accountHex: String) = friendInviteGrant(accountHex, again = false)

    /** [again]: also rewrite answers given before. */
    private suspend fun friendInviteGrant(accountHex: String, again: Boolean) {
        loadInvites()
        val hex = accountHex.lowercase()
        val matches = issuedInvites.flatMap { inv -> inv.guests.filter { it.acceptorHex == hex && (again || it.grantedAt == 0L) }.map { inv to it } }
        if (matches.isEmpty()) return
        val hello = inviteHello() ?: return
        var any = false
        for ((inv, guest) in matches) {
            val t = runCatching { uniffi.haven_ffi.friendInviteSlotTicket(uniffi.haven_ffi.friendTicketParse(inv.ticket), slotBytes(guest.slot)) }.getOrNull() ?: continue
            val key = runCatching { uniffi.haven_ffi.friendInviteGrantKey(t) }.getOrNull() ?: continue
            val expires = uniffi.haven_ffi.friendInviteBlobExpires(inviteNow().toULong())
            val blob = runCatching { uniffi.haven_ffi.friendInviteBuildGrant(t, expires, hello) }.getOrNull() ?: continue
            val hosted = runCatching { relayHost?.localPut(key, blob) == true }.getOrDefault(false)
            val puts = boundedFanOut(inviteRelays()) { relay -> invitePut(relay, key, blob) }
            if (hosted || puts.any { it }) {
                any = true
                guest.grantedAt = inviteNow()
                saveInvites()
                Log.i(TAG, "friend-invite: grant parked")
            }
        }
        if (any && !again) pushWake(hex, null, null, silent = true)   // the acceptor's grant poll completes it now
    }

    /** The sender account hex inside a hello body ([LP cid][LP name][LP bundle][profile]). */
    private fun helloSenderHex(body: ByteArray): String? =
        helloBundle(body)?.let { b -> runCatching { uniffi.haven_ffi.bundleNodeHex(b) }.getOrNull() }

    /** The sender's bundle inside a hello body. */
    private fun helloBundle(body: ByteArray): ByteArray? {
        // LP here is the HELLO wire's u16-LE prefix — NOT the enroll/invite wires' u32.
        var i = 0
        fun lp(): ByteArray? {
            if (body.size < i + 2) return null
            val n = (body[i].toInt() and 0xff) or ((body[i + 1].toInt() and 0xff) shl 8)
            i += 2
            if (body.size < i + n) return null
            val out = body.copyOfRange(i, i + n)
            i += n
            return out
        }
        lp() ?: return null
        lp() ?: return null
        return lp()
    }

    val nodeIdHex: String get() = core.nodeIdHex

    /** The shareable invite link, carrying my device node id(s) as `?d=` dial hints — the scanner's
     *  only reachable ids for me until my signed roster arrives (device-seed transport bootstrap). */
    fun inviteUri(): String {
        val acct = nodeIdHex.lowercase()
        val mine = LinkedHashSet<String>()
        runCatching { mine.add(social.myDeviceNodeHex()) }
        for (d in runCatching { social.deviceNodeIdsFor(acct) }.getOrDefault(emptyList())) {
            if (d.lowercase() != acct) mine.add(d)
        }
        return friendInviteEmbed(InviteHints.embed(core.inviteUri(), mine.toList()))
    }

    // ---- Multi-circle ----

    val activeCircle = mutableStateOf(DEFAULT_CIRCLE)
    var circlesVersion = mutableStateOf(0); private set

    /** Non-DM circles, for the feed switcher. Filters any tombstone-deleted circle (belt-and-suspenders:
     *  a sync race can re-materialize one before its `circle-deleted:` record applies). */
    fun feedCircles(): List<uniffi.haven_ffi.CircleInfoFfi> =
        circlesSnapshot().filter { !it.id.startsWith("dm:") && !CircleDeletion.isDeleted(it.id) }

    /**
     * The engine's circle list, safe to read from composition.
     *
     * `circles()` takes the engine lock, and composition reads it for every circle-name label and the
     * switcher — so on main it waited behind whatever background ingest/export held the lock (an ANR
     * when that is seconds). Off main this reads the engine and refreshes the cache; ON main it
     * returns the last list read and refreshes it in the background, bumping [circlesVersion] when
     * it changed so composition re-reads. Empty until the first read lands (labels fall back).
     */
    fun circlesSnapshot(): List<uniffi.haven_ffi.CircleInfoFfi> {
        if (onMainThread()) {
            refreshCirclesCacheAsync()
            return circlesCache ?: emptyList()
        }
        val fresh = runCatching { social.circles() }.getOrNull() ?: return circlesCache ?: emptyList()
        circlesCache = fresh
        return fresh
    }
    @Volatile private var circlesCache: List<uniffi.haven_ffi.CircleInfoFfi>? = null
    private val circlesRefreshQueued = java.util.concurrent.atomic.AtomicBoolean(false)
    private fun refreshCirclesCacheAsync() {
        if (!circlesRefreshQueued.compareAndSet(false, true)) return
        scope.launch {
            try {
                val fresh = runCatching { social.circles() }.getOrNull() ?: return@launch
                val changed = fresh != circlesCache
                circlesCache = fresh
                if (changed) withContext(Dispatchers.Main) { circlesVersion.value++ }
            } finally {
                circlesRefreshQueued.set(false)
            }
        }
    }

    /**
     * Collapse any SUPERSEDED legacy circle (one carried onto a creator-bound successor via upgrade or
     * follow) into a single row, and heal duplicates that already exist. Converts the engine's per-device
     * `supersededCircleIds()` signal into the SAME synced, LWW deletion tombstone used for deleting a
     * circle — so self-sync honors it on every device and can never resurrect the legacy row. Mirrors iOS
     * FeedStore.refreshCircles. Runs at launch, after an upgrade/follow, and on each self-sync apply.
     */
    fun reconcileSupersededCircles() {
        val superseded = runCatching { social.supersededCircleIds() }.getOrDefault(emptyList())
        if (superseded.isEmpty()) return
        var changed = false
        for (legacy in superseded) {
            if (CircleDeletion.isDeleted(legacy)) continue
            val successor = runCatching { social.circleSuccessor(legacy) }.getOrNull() // capture BEFORE leaving
            CircleDeletion.markDeleted(legacy)               // LWW tombstone → syncs to all my devices
            runCatching { social.leaveCircle(legacy) }       // drop the duplicate row from the engine
            if (activeCircle.value == legacy) activeCircle.value = successor ?: DEFAULT_CIRCLE
            changed = true
        }
        if (changed) { persist(); bumpCircles() }
    }

    /** What to SHOW a circle as: my own private nickname if I've set one, else its real name. The
     *  real name is what travels on the wire and what everyone else sees — renaming it for myself
     *  must never rename it for them, so the nickname is resolved only here, at display time. */
    fun circleName(id: String): String =
        CircleSettings.displayName(id, realCircleName(id))

    /** The circle's name as it actually is on the wire — for the rename field (which edits the shared
     *  name) and for anything that PUTS a name on the wire, where a private nickname must not leak. */
    fun realCircleName(id: String): String =
        circlesSnapshot().firstOrNull { it.id == id }?.name ?: "My Circle"

    fun createCircle(name: String): String {
        // Mint a creator-BOUND id: it commits to this account, so every member establishes the circle's
        // creator from the id itself rather than from a claim on the wire. This also pins + announces
        // the creator, so no separate setCircleCreator call is needed here.
        val id = social.createCircleOwned(name)
        // §2 — remembered so the pin is re-applied on every launch (it isn't persisted as a keying decision).
        markCreatedCircle(id)
        CircleDeletion.markRecreated(id)   // a freshly-created circle is not deleted (LWW)
        persist(); bumpCircles()
        setActiveCircle(id)
        selfSyncNudge()   // a new circle should appear on my other devices in seconds, not minutes
        return id
    }

    // ---- Carrying an older circle onto one with a verified owner -------------------------

    /** Upgrade offers on [circleId] I haven't followed — "so-and-so says this circle's replacement is
     *  theirs". Each is verified as genuinely from its signer, but NOT as proof they made the circle:
     *  legacy circles never recorded an owner, so nothing can establish that. The user decides — see
     *  CircleUpgradeBanner. More than one offer is a legitimate state; all of them are surfaced. */
    fun pendingCircleUpgrades(circleId: String): List<CircleUpgradeOffer> =
        runCatching { social.pendingCircleUpgrades(circleId) }.getOrDefault(emptyList())

    /** A legacy circle with no verified owner yet — the app can offer to upgrade it, and the offer is
     *  shown to ANY member (no device records who made a pre-1.0.7 circle; the follow side names each
     *  claimant). Excludes owned (`c1`) ids, the personal `default` circle, and two-party `dm:` threads.
     *  Empty circle admins is the core's authoritative "no owner root yet" signal — so this no longer
     *  depends on the per-device created-circles record that legacy circles never had. */
    fun circleIsUpgradable(circleId: String): Boolean {
        if (circleId.startsWith("c1") || circleId == DEFAULT_CIRCLE || circleId.startsWith("dm:")) return false
        return runCatching { social.circleAdmins(circleId).isEmpty() }.getOrDefault(false)
    }

    /** Offer to carry a circle I made onto its replacement: mints the replacement, carries the members
     *  over, and puts the signed offer on the old circle's lane. Returns the replacement's id. */
    fun offerCircleUpgrade(circleId: String): String? {
        val id = runCatching { social.upgradeCircle(circleId) }.getOrNull() ?: return null
        // §2 — remembered so the pin is re-applied on every launch, like any circle I made.
        markCreatedCircle(id)
        CircleDeletion.markRecreated(id)          // the fresh successor is not deleted (LWW)
        reconcileSupersededCircles()              // collapse the now-superseded legacy circle to one row
        persist(); bumpCircles()
        setActiveCircle(id)
        selfSyncNudge()   // the successor + supersession tombstone travel to my other devices now
        return id
    }

    /** Follow someone's offer: stand up the replacement and pin them as its verified owner. Only ever
     *  called from an explicit tap — the banner has already named who is claiming the circle, because
     *  nothing can prove the claim and whoever is followed can remove people. */
    fun followCircleUpgrade(circleId: String, newCircleId: String): Boolean {
        val ok = runCatching { social.acceptCircleUpgrade(circleId, newCircleId) }.getOrDefault(false)
        if (!ok) return false
        CircleDeletion.markRecreated(newCircleId)   // the fresh successor is not deleted (LWW)
        reconcileSupersededCircles()                // collapse the now-superseded legacy circle to one row
        persist(); bumpCircles()
        setActiveCircle(newCircleId)
        selfSyncNudge()   // the followed successor + supersession tombstone travel now
        return true
    }

    /**
     * §2 — delegate circle admin to a member (creator/admin only; account-signed, higher-version-wins,
     * propagates on the control lane). Admin authority is what gates [mlsRemoveMember]. Call this on an
     * admin promotion. Returns whether the grant was authored (false if unauthorized / seedless).
     */
    fun promoteCircleAdmin(circleId: String, contactHex: String): Boolean {
        if (core.seedless) return false                             // account-key holder only
        val ok = runCatching { social.grantCircleAdmin(circleId, contactHex) }.getOrDefault(false)
        if (ok) { persist(); scope.launch { runCatching { SelfSyncCoordinator.sync(social) } } }
        return ok
    }

    /** Where a circle (or a conversation) stands on web devices — browsers linked to a member's
     *  account. Reads the engine: call off main. */
    fun circleWebAccess(circleId: String): uniffi.haven_ffi.CircleWebAccessFfi? =
        runCatching { social.circleWebAccess(circleId) }.getOrNull()

    /** State my account's position on web devices in a circle. Account-key-signed (false on a linked
     *  device), rides the circle's control lane, and re-keys the circle if its answer changes. */
    fun setCircleWebAccess(circleId: String, allow: Boolean): Boolean {
        if (core.seedless) return false                             // account-key holder only
        val ok = runCatching { social.setCircleWebAccess(circleId, allow) }.getOrDefault(false)
        if (ok) {
            persist()
            // Publish it now, not with the next scheduled sync: the position and the key commit that
            // follows a change of answer go to the circle's mailbox for every member to pick up.
            scope.launch { runCatching { backfillMailbox(circleId) }; runCatching { SelfSyncCoordinator.sync(social) } }
        }
        return ok
    }

    fun renameCircle(id: String, name: String) {
        runCatching { social.renameCircle(id, name) }; persist(); bumpCircles()
        selfSyncNudge()   // the new name rides the circle: record to my other devices now
    }

    fun leaveCircle(id: String) {
        if (id == DEFAULT_CIRCLE) return
        CircleDeletion.markDeleted(id)   // LWW tombstone so a sibling's circle: record can't re-create it
        runCatching { social.leaveCircle(id) }
        if (activeCircle.value == id) activeCircle.value = DEFAULT_CIRCLE
        persist(); bumpCircles()
        selfSyncNudge()   // the deletion tombstone travels now, before a sibling can re-broadcast the row
    }

    /** Add an existing contact to a circle + greet them there so it forms on their side. */
    fun addToCircle(circleId: String, contactIdHex: String) {
        CircleRemovals.remove(circleId, contactIdHex)   // deliberate re-add un-bans them (parity with iOS)
        runCatching { social.clearCircleRemoval(circleId, contactIdHex) }   // …and lift the engine tombstone
        runCatching { social.addExistingToCircle(circleId, contactIdHex) }
        persist(); bumpCircles()
        sendHello(circleId, contactIdHex)
        selfSyncNudge()   // membership change (add / re-add) — push to my other devices now
    }

    fun setActiveCircle(id: String) {
        activeCircle.value = id
        prefs.edit().putString("activeCircle", id).apply()   // survive relaunch
    }

    private fun bumpCircles() {
        // Re-read the list for main's cache FIRST, so the recomposition this bump triggers sees it.
        scope.launch {
            runCatching { social.circles() }.getOrNull()?.let { circlesCache = it }
            withContext(Dispatchers.Main) { circlesVersion.value++ }
        }
    }

    /** Resolve a feed item's short author id (8 hex) to the contact's FULL node id, or null if we
     *  don't hold them. The short id is all a feed item carries, but anything addressed to a person
     *  (a DM, a sealed frame) needs the full hex. Mirrors iOS `ContactsStore.idHex(forNodePrefix:)`. */
    fun idHexFor(authorShort: String): String? =
        if (authorShort.isEmpty()) null else contacts.firstOrNull { it.idHex.startsWith(authorShort) }?.idHex

    /** Is this full node id someone in my circles? */
    fun isContact(hex: String): Boolean = contacts.any { it.idHex.equals(hex, ignoreCase = true) }

    /** Resolve a feed item's short author id (8 hex) to a contact's display name. */
    fun displayName(authorShort: String): String =
        contacts.firstOrNull { it.idHex.startsWith(authorShort) }?.name
            ?: if (authorShort.length >= 6) "Someone (${authorShort.take(6)})" else authorShort

    // ---- Inbound dispatch (called off-main by the Rust node) -----------------------------

    override fun onInbound(fromHex: String, payload: ByteArray) =
        onInbound(payload, viaNearby = false, senderDevice = fromHex.ifEmpty { null })

    /** [viaNearby] = arrived over the local proximity mesh. A Hello from an UNKNOWN node over nearby
     *  must NOT spawn a connection request (proximity != intent to connect — that was request spam);
     *  only targeted iroh/relay invites prompt. */
    /** [senderDevice] = the AUTHENTICATED transport id the frame arrived from (null for nearby /
     *  relay-unwrapped frames). A direct HELLO teaches us a dialable device id for its account —
     *  the reply-path bootstrap (an invitee holds no invite hints for the initiator). */
    fun onInbound(payload: ByteArray, viaNearby: Boolean, senderDevice: String? = null) {
        if (payload.isEmpty()) return
        senderDevice?.let { teachRelayInterfacesOnContact(it) }
        val type = payload[0].toInt() and 0xFF
        val body = payload.copyOfRange(1, payload.size)
        // Call frames lead with a 64-char sender hex — drop blocked senders early (parity with iOS).
        if (type in intArrayOf(Wire.MEDIA_REQ, Wire.MEDIA_RESUME_REQ, CallWire.INVITE, CallWire.ACCEPT,
                CallWire.HANGUP, CallWire.OFFER,
                CallWire.ANSWER, CallWire.ICE, CallWire.GROUP_INVITE, CallWire.CAMERA,
                Wire.MEDIA_WANTED, Wire.MEDIA_AVAILABLE)) {
            if (body.size >= 64) {
                val head = String(body.copyOfRange(0, 64), Charsets.UTF_8)
                if (head.length == 64 && blocked.contains(head)) return
            }
        }
        scope.launch {
            withContext(Dispatchers.Main) { internetActive.value = true }
            when (type) {
                Wire.HELLO -> { handleHello(body, viaNearby, senderDevice); retryParkedRelayAnnounces() }
                Wire.DEVICE_ENROLL -> handleEnrollmentRequest(body)
                Wire.DEVICE_GRANT -> handleDeviceGrant(body)
                Wire.SEEDLESS_ENROLL_REQ -> handleSeedlessEnrollRequest(body)
                Wire.SEEDLESS_ENROLL_GRANT -> handleSeedlessEnrollGrant(body)
                Wire.EVENT -> { handleEvent(body, senderDevice, viaNearby); retryParkedRelayAnnounces() }
                Wire.RELAY_NODE -> handleRelayNode(body)
                Wire.RELAY -> handleRelay(body, viaNearby)
                Wire.PRESIGN -> handlePresignBootstrap(body)
                Wire.MEDIA_REQ -> handleMediaRequest(body, viaNearby)
                // 33 = the same ask carrying a bitmap of what the requester already holds, so we serve
                // only the holes. Plaintext with frame 3's blocked-sender check for the reason in Wire.
                Wire.MEDIA_RESUME_REQ -> handleMediaResumeRequest(body, viaNearby)
                Wire.MEDIA_CHUNK -> handleMediaChunk(body)
                Wire.DEVICE_ROSTER -> handleDeviceRosterAnnounce(body)
                Wire.KEY_HANDOFF_REQ -> handleKeyHandoffRequest(senderDevice)
                Wire.KEY_HANDOFF -> handleKeyHandoff(body)
                // 30 (handled-elsewhere) rides the same sealed+signed path: it can silence a ringing
                // device, so it must be no more forgeable than an invite or a hangup. 22 (camera
                // state) was declared and handled in CallManager but never routed here, so a peer
                // turning their camera off left everyone staring at a frozen last frame.
                CallWire.INVITE, CallWire.ACCEPT, CallWire.HANGUP, CallWire.OFFER,
                CallWire.ANSWER, CallWire.ICE, CallWire.GROUP_INVITE, CallWire.HANDLED_ELSEWHERE,
                // 35 must be routed too, or the handler added for it never runs and an established
                // call ended on another device leaves THIS one in a dead call.
                CallWire.ENDED_ELSEWHERE,
                // The router opens + verifies the frame HERE, off main (an engine call that waits on
                // the engine lock), and hops to main only for CallManager's signaling state.
                CallWire.CAMERA ->
                    callRouter?.invoke(type, body)
                // 31/32 are media frames, not call signaling, so they're handled here rather than in
                // CallManager — but they borrow the call path's sealing because one asks an author to
                // spend upload bandwidth and the other triggers a notification and a fetch.
                Wire.MEDIA_WANTED -> handleMediaWanted(body)
                // Off main: opening is an engine call, and the handler decrypt-checks and deletes
                // blobs. Only its Compose-state edits hop to main (see handleMediaAvailable).
                Wire.MEDIA_AVAILABLE -> handleMediaAvailable(body)
                Wire.HISTORY_REQ -> handleHistoryRequest(body)
                // 36 is only a "look now" hint from one of my devices: the request itself is on the
                // account lane, which only my own devices can write, so it carries no authority.
                Wire.HISTORY_NUDGE -> HistoryHandoff.shared?.poke()
                else -> Log.d(TAG, "ignoring frame type $type (not yet handled)")
            }
        }
    }

    /** CallManager registers here to receive call frames (kept as a hook to avoid a hard dependency). */
    var callRouter: (suspend (type: Int, body: ByteArray) -> Unit)? = null

    /** Send a call signaling frame to one node (used by CallManager): direct AND live-forwarded
     *  through the circle relays (frame 9 — the relay host unwraps + sends it onward over its own
     *  connections). Cross-NAT fallback: a callee whose direct dial back to the caller fails still
     *  lands the ACCEPT within the ring window (the push rings, but the answer path was direct-only). */
    fun sendCallFrame(type: Int, payload: ByteArray, toNodeHex: String) {
        val frame = Wire.frame(type, payload)
        // A call is the user saying "this person, now": a peer sitting in a 2–30 min dial backoff from
        // earlier failures must be tried immediately, not when the cooldown happens to expire.
        if (CallDialPolicy.forgivesBackoff(type)) forgiveDials(toNodeHex)
        sendFrame(type, payload, toNodeHex)
        val dests = LinkedHashSet<String>()
        // Prefer roster device ids for this account; fall back to account hex + invite hints.
        dests.addAll(runCatching { social.deviceNodeIdsFor(toNodeHex) }.getOrDefault(emptyList()))
        dests.add(toNodeHex.lowercase())
        if (dests.size <= 1) dests.addAll(deviceHintsFor(toNodeHex))
        if (dests.isEmpty()) dests.add(toNodeHex)
        originateRelayInternet(dests.toList(), frame)
        if (!CallDialPolicy.usesCallMailbox(type)) return
        // HTTP live-lane when iroh dial is unreachable (mailbox __live__/<dest>/).
        // Only fan out to account + roster devices — not every historical hint (floods ICE/answer).
        val liveDests = LinkedHashSet<String>()
        liveDests.add(toNodeHex.lowercase())
        liveDests.addAll(runCatching { social.deviceNodeIdsFor(toNodeHex) }.getOrDefault(emptyList()))
        if (liveDests.size <= 1) liveDests.addAll(deviceHintsFor(toNodeHex).take(2))
        scope.launch { uploadLiveCallFrame(liveDests.toList(), frame) }
    }

    /** PUT sealed call wire frames under haven/mailbox/<circle>/__live__/<dest>/<hash>. */
    private suspend fun uploadLiveCallFrame(dests: List<String>, frame: ByteArray) {
        if (!ready || dests.isEmpty() || frame.isEmpty()) return
        val circles = LinkedHashSet<String>()
        circles.add(DEFAULT_CIRCLE)
        runCatching {
            for (c in social.circles()) {
                if (c.id.startsWith("dm:")) circles.add(c.id)
            }
        }
        val h = MessageDigest.getInstance("SHA-256").digest(frame)
            .joinToString("") { "%02x".format(it) }
        val cleanDests = dests.map { it.lowercase() }.filter { it.length == 64 }.distinct()
        if (cleanDests.isEmpty()) return
        for (circleId in circles) {
            for (dest in cleanDests) {
                val key = "haven/mailbox/$circleId/__live__/$dest/$h"
                var landed = false
                for (nodeHex in relaysFor(circleId)) {
                    if (nodeHex.startsWith("s3:")) continue
                    val entry = relayEntries[nodeHex] ?: continue
                    if (entry.httpToken.isEmpty()) continue
                    for (base in httpUrlsFor(entry)) {
                        val r = relayHttpPut(base, entry.httpToken, key, frame)
                        if (r.isSuccess) {
                            landed = true
                            markRelayOk(nodeHex)
                            Log.i(TAG, "live-call http-put OK type=${frame[0].toInt() and 0xFF} to=${dest.take(8)} relay=${nodeHex.take(8)}")
                            break
                        }
                        if (r.exceptionOrNull() is RelayForbidden) {
                            noteRefused(nodeHex, "live-call put")
                            break
                        }
                        markHttpUrlBad(base)
                    }
                    if (landed) break
                }
                // Do NOT markSeen on put — the destination must still be able to list+ingest.
                // (Content-addressed keys make re-puts idempotent without a local skip.)
            }
        }
    }

    /** Poll __live__/<me>/ call frames and dispatch to callRouter. */
    private suspend fun pollLiveCallFrames(): Boolean {
        if (!ready) return false
        ensureSeenMailboxLoaded()
        val meDev = runCatching { social.myDeviceNodeHex() }.getOrDefault("").lowercase()
        val meAcct = nodeIdHex.lowercase()
        val mine = listOf(meDev, meAcct).filter { it.length == 64 }.distinct()
        if (mine.isEmpty()) return false
        val circles = LinkedHashSet<String>()
        circles.add(DEFAULT_CIRCLE)
        runCatching { for (c in social.circles()) circles.add(c.id) }
        var changed = false
        val callTypes = setOf(
            CallWire.INVITE, CallWire.ACCEPT, CallWire.HANGUP, CallWire.OFFER,
            CallWire.ANSWER, CallWire.ICE, CallWire.GROUP_INVITE,
            CallWire.HANDLED_ELSEWHERE, CallWire.ENDED_ELSEWHERE, CallWire.CAMERA,
        )
        for (circleId in circles) {
            val relays = relaysFor(circleId).toMutableList()
            if (defaultRelayHex.isNotEmpty() && circleInheritsRelay(circleId, defaultRelayHex)) relays.add(defaultRelayHex)
            for (nodeHex in relays.distinct()) {
                if (nodeHex.startsWith("s3:")) continue
                val entry = relayEntries[nodeHex] ?: continue
                if (entry.httpToken.isEmpty()) continue
                for (who in mine) {
                    val prefix = "haven/mailbox/$circleId/__live__/$who/"
                    // Delta-LIST: echo the last digest for this (relay, prefix) so the idle 2s/12s
                    // sweeps of every DM×device lane collapse to bodiless 204s — this LIST was ~98%
                    // of the path-proxy log (the __live__ storm).
                    val digestKey = "$nodeHex|$prefix"
                    for (base in httpUrlsFor(entry)) {
                        val cached = synchronized(mailboxListDigests) { mailboxListDigests[digestKey] }
                        val listed = relayHttpListDelta(base, entry.httpToken, prefix, cached)
                        if (listed.isFailure) {
                            if (listed.exceptionOrNull() is RelayForbidden) break
                            markHttpUrlBad(base)
                            continue
                        }
                        markRelayOk(nodeHex)
                        val (keys, respDigest) = listed.getOrDefault(null to null)
                        if (keys == null) break   // 204: unchanged key set — nothing to GET
                        for (key in keys) {
                            // Claim the key immediately so a concurrent 2s poll cannot double-dispatch.
                            if (isMailboxSeen(key)) continue
                            markMailboxSeen(key)
                            val env = relayHttpGet(base, entry.httpToken, key).getOrNull() ?: continue
                            if (env.isEmpty()) continue
                            val type = env[0].toInt() and 0xFF
                            val body = env.copyOfRange(1, env.size)
                            if (type in callTypes) {
                                callRouter?.invoke(type, body)   // opens off main, handles on main
                                Log.i(TAG, "live-call http-ingest type=$type key=${key.substringAfterLast('/').take(12)}")
                                changed = true
                            }
                        }
                        // Every listed key was claimed above, so the digest may be committed — a 204
                        // next poll skips nothing we still owe a GET.
                        if (!respDigest.isNullOrEmpty()) synchronized(mailboxListDigests) {
                            mailboxListDigests[digestKey] = respDigest
                            if (mailboxListDigests.size > 500) mailboxListDigests.clear()
                        }
                        break
                    }
                }
            }
        }
        return changed
    }

    // ---- "Tell me when this media is back" (frames 31/32; iOS parity) ---------------------

    /** Body of both media frames: `[hex64 me][LP ref][LP circleId][LP postId]`. */
    private fun mediaFrameBody(ref: String, circleId: String, postId: String): ByteArray =
        HavenKeys.mediaFrameBody(nodeIdHex, ref, circleId, postId)

    /** (from, ref, circleId, postId) — null if the frame is malformed. */
    private fun parseMediaFrame(body: ByteArray): HavenKeys.MediaFrame? =
        HavenKeys.parseMediaFrame(body)?.takeIf { MediaRefSafety.isSafe(it.ref) }


    /**
     * Ask a post's AUTHOR to re-upload media a relay has swept, and remember that I asked.
     *
     * The request rides the sealed frame path, which means the circle mailbox carries it: an author
     * who is offline for a week gets it the moment they next sync. That is the whole mechanism —
     * nothing is parked on a relay by hand, and no relay change was needed.
     */
    fun requestMediaWhenAvailable(ref: String, circleId: String, postId: String, authorShort: String,
                                  manual: Boolean = false) {
        if (!MediaRefSafety.isSafe(ref)) return
        val authorHex = idHexFor(authorShort)
        if (authorHex == null) {
            // MINE, AND THIS DEVICE HAS NO COPY. `idHexFor` cannot resolve me — I am not my own
            // contact — so a post I authored on ANOTHER of my devices landed here and gave up, every
            // time, including behind the "Notify me when it's back" button. "My own media needs
            // nobody's permission" is true of the ACCOUNT and false of the DEVICE: the device that
            // holds it is the one to ask. (Apple parity: `requestMediaWhenAvailable`.)
            val mine = authorShort.isEmpty() || social.myNodeHex().startsWith(authorShort, ignoreCase = true)
            if (mine && !LocalMedia.has(ref)) {
                Log.i(TAG, "media-wanted ${ref.take(10)}: MINE but no plaintext here — asking my other devices")
                MediaWantedStore.add(ref, manualAsk = manual)
                val ask = nodeIdHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8)
                liveDeliverToMyDevices(Wire.MEDIA_REQ, ask)
                return
            }
            Log.i(TAG, "media-wanted ${ref.take(10)}: author not resolvable — cannot ask")
            return
        }
        // `manual` rides into the store, which persists it — an author offline for a week must
        // still be able to earn the notification a person actually asked for.
        MediaWantedStore.add(ref, manualAsk = manual)
        CallManager.sealedSend(Wire.MEDIA_WANTED, mediaFrameBody(ref, circleId, postId), authorHex)
        Log.i(TAG, "media-wanted ${ref.take(10)} → author ${authorHex.take(8)}")
    }

    /**
     * Author side: someone wants media from a post of mine that a relay no longer holds. If I still
     * have the original, put it back on a relay we share and tell them when it lands.
     *
     * This is the point of the feature: media stays reachable for as long as its AUTHOR keeps a
     * copy, rather than for as long as a relay's retention window.
     */
    /** Refs we've recently put back, and refs a re-upload is in flight for. A frame 31 costs the
     *  RECIPIENT a full blob upload, so an unbounded one-upload-per-frame handler is a bandwidth
     *  amplifier a circle member can point at us. Within the cooldown we answer from what we already
     *  did — re-sending frame 32 is cheap and is the honest answer, because the blob really is back. */
    private val mediaServedAt = LinkedHashMap<String, Long>()
    private val mediaServing = HashSet<String>()
    private const val MEDIA_RESERVE_COOLDOWN_MS = 10 * 60 * 1000L

    private suspend fun handleMediaWanted(sealedBody: ByteArray) {
        val body = CallManager.openSealed(Wire.MEDIA_WANTED, sealedBody) ?: return
        val f = parseMediaFrame(body) ?: return
        if (!isContact(f.from)) return   // only my circle may ask
        // Only serve a circle they're actually in — a request NAMES a circle, and naming one is not
        // the same as belonging to it.
        val members = runCatching { social.contactNodeIds(f.circleId) }.getOrDefault(emptyList())
        if (members.none { it.equals(f.from, ignoreCase = true) || it.lowercase().startsWith(f.from.take(16)) }) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)} from ${f.from.take(8)} — not a member of ${f.circleId.take(12)}, ignoring")
            return
        }
        if (!LocalMedia.has(f.ref)) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)} from ${f.from.take(8)} — I don't hold it either")
            return
        }
        // Holding the SEALED blob is not enough to repair it — see the iOS handler. The asker almost
        // certainly is not one of its recipients, and only a FRESH seal from the PLAINTEXT can add
        // them. If we cannot open our own copy we cannot re-seal it, and answering would put back
        // byte-identical bytes and report success. Stay quiet so the ask reaches a device that can.
        if (LocalMedia.load(f.circleId, f.ref) == null) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)} from ${f.from.take(8)} — cannot open our own copy; cannot re-seal, not answering")
            return
        }
        // Already put this one back a moment ago (or two people asked at once): don't pay for the
        // upload again, just answer. The blob is on the relay either way, which is all 32 claims.
        val now = System.currentTimeMillis()
        val servedRecently = synchronized(mediaServedAt) {
            val at = mediaServedAt[f.ref]
            at != null && now - at < MEDIA_RESERVE_COOLDOWN_MS
        }
        if (servedRecently) {
            CallManager.sealedSend(Wire.MEDIA_AVAILABLE, mediaFrameBody(f.ref, f.circleId, f.postId), f.from)
            Log.i(TAG, "media-wanted ${f.ref.take(10)}: served recently — re-answering without re-upload")
            return
        }
        if (!synchronized(mediaServing) { mediaServing.add(f.ref) }) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)}: re-upload already in flight — dropping duplicate ask")
            return
        }
        Log.i(TAG, "media-wanted ${f.ref.take(10)} from ${f.from.take(8)} — re-uploading to a shared relay")
        // force = true: the "already has it" probe consults a ledger and the relay's own answer, and
        // a relay that has SWEPT the blob is exactly the case where both can say "held" and skip the
        // upload the asker is waiting for.
        val ok = try {
            uploadMedia(f.circleId, f.ref, force = true, reseal = true)
        } finally {
            synchronized(mediaServing) { mediaServing.remove(f.ref) }
        }
        if (!ok) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)}: re-upload failed — they'll re-ask")
            return
        }
        synchronized(mediaServedAt) {
            mediaServedAt[f.ref] = now
            while (mediaServedAt.size > 500) mediaServedAt.remove(mediaServedAt.keys.first())
        }
        CallManager.sealedSend(Wire.MEDIA_AVAILABLE, mediaFrameBody(f.ref, f.circleId, f.postId), f.from)
        Log.i(TAG, "media-wanted ${f.ref.take(10)}: back on a relay, told ${f.from.take(8)}")
    }

    /**
     * Author-side push-ahead: a FRESH post's blob just reached a relay (priority backup lane) —
     * proactively tell the whole circle with the SAME frame-32 shape as the ask-back reply, plus a
     * silent push so a backgrounded member wakes and prefetches. This is what makes media drop in
     * WITH the post instead of on the recipient's next missing-media sweep. postId is best-effort
     * (a deep-link nicety); the receiver keys on the ref. Apple FeedStore.announceMediaLanded.
     */
    private fun announceMediaLanded(ref: String, circleId: String) {
        val post = runCatching {
            social.feed(circleId, nowMs(), null).firstOrNull { item ->
                item.isMe && (item.media.contains(ref) ||
                    MediaVariants.allPreviews(item.media).contains(ref) ||
                    MediaVariants.allThumbs(item.media).contains(ref) ||
                    item.media.mapNotNull { MediaVariants.parsePoster(it)?.second }.contains(ref))
            }
        }.getOrNull()
        // Only a FRESH post's media is news (Apple parity). Old media re-uploaded for ONE asker
        // (media-wanted re-seal) used to wake every member with a push per blob.
        if (post == null || System.currentTimeMillis().toULong() - post.createdAt >= 600_000uL) return
        val postId = post.id
        val body = mediaFrameBody(ref, circleId, postId)
        for (member in runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())) {
            CallManager.sealedSend(Wire.MEDIA_AVAILABLE, body, member)
            pushWake(member, ciphertextB64 = null, eventB64 = null, silent = true)
        }
        Log.i(TAG, "media-landed ${ref.take(10)} announced to circle ${circleId.take(12)}")
    }

    /** Per-ref throttle for acting on unsolicited frame-32 announces (the author push-ahead). */
    private val announcedMediaAt = HashMap<String, Long>()

    /** Requester side: media I asked about is back. Notify with a deep link straight to the post. */
    private fun handleMediaAvailable(sealedBody: ByteArray) {
        val body = CallManager.openSealed(Wire.MEDIA_AVAILABLE, sealedBody) ?: return
        val f = parseMediaFrame(body) ?: return
        if (!isContact(f.from)) return
        if (!MediaWantedStore.isWanted(f.ref)) {
            // Not something we asked for → an author's push-ahead announce (their fresh post's
            // media just landed on a relay). Prefetch it anyway — bounded, deduped, and data-saver
            // aware (videos stay tap-to-play under super data saver). No notification: the POST's
            // banner is the news; this is just its media arriving on time. Apple parity.
            if (LocalMedia.isSynthetic(f.ref) || LocalMedia.has(f.ref) ||
                EvictedMediaStore.contains(f.ref)) return
            val saver = runCatching { ProfileStore.get(appContext).dataSaverActive }.getOrDefault(false)
            if (saver && !(f.ref.startsWith("img_") || f.ref.startsWith("i:") ||
                    f.ref.startsWith("aud_") || f.ref.startsWith("a:") || f.ref.startsWith("file_"))) return
            val now = System.currentTimeMillis()
            synchronized(announcedMediaAt) {
                val last = announcedMediaAt[f.ref]
                if (last != null && now - last < 60_000) return
                announcedMediaAt[f.ref] = now
                if (announcedMediaAt.size > 500) announcedMediaAt.clear()
            }
            synchronized(fastReq) { fastReq.remove(f.ref) }   // it's on a relay NOW — restart the lane
            scope.launch(Dispatchers.Main) { waitingForSenderMedia.remove(f.ref) }
            val cid = if (runCatching { social.circles() }.getOrDefault(emptyList())
                    .any { it.id == f.circleId }) f.circleId else activeCircle.value
            enqueueRestore(cid, f.ref)
            Log.i(TAG, "media-available ${f.ref.take(10)}: announced by ${f.from.take(8)} — prefetching")
            onUnusableRelayHint(cid, f.ref, f.from)
            return
        }
        MediaWantedStore.clear(f.ref)
        scope.launch(Dispatchers.Main) { unavailableMedia.remove(f.ref); waitingForSenderMedia.remove(f.ref) }
        synchronized(fastReq) { fastReq.remove(f.ref) }
        EvictedMediaStore.clear(f.ref)
        // A blob we HOLD but cannot open must be dropped before the pull, or nothing happens:
        // downloadEvicted returns early on `LocalMedia.has(ref)`, so the reader kept its broken
        // copy and ignored the very re-seal it just asked for. The author only re-uploads because
        // we said we could not read it, so the local bytes are exactly the ones to discard.
        // `false` (opened for no circle) AND `null` (could not even be judged — a legacy JSON
        // envelope too large to parse) both mean "the copy we hold is no use to us". Only the
        // false case was handled, so a blob that failed to PARSE kept its broken bytes forever and
        // ignored the very re-seal it asked for — the last stuck video on a real device.
        if (LocalMedia.has(f.ref) && LocalMedia.opensForAnyCircle(f.ref) != true) {
            Log.i(TAG, "media-available ${f.ref.take(10)}: dropping our unreadable copy so the re-seal can land")
            LocalMedia.delete(f.ref)
            unopenableMedia.remove(f.ref)
            saveUnopenable()
        }
        downloadEvicted(f.ref)   // pull it now, while we know it's there
        // Silent unless the user personally asked. The automatic sweep repairs media constantly and
        // nobody needs to be told; they need the picture to appear, which it now does.
        if (!MediaWantedStore.takeManual(f.ref)) {
            Log.i(TAG, "media-wanted ${f.ref.take(10)}: author says it's back — fetching (automatic, no notification)")
            return
        }
        val who = displayName(f.from.take(8))
        Notifications.notify(
            appContext,
            "Media is available again",
            "$who put back the media you asked for.",
            deepLink = if (f.postId.isEmpty()) null else DeepLink.internalPostUrl(f.circleId, f.postId),
        )
        Log.i(TAG, "media-wanted ${f.ref.take(10)}: author says it's back — fetching")
    }

    // ---- Frame-9 mesh relay (internet live-forward; wire parity with iOS emitRelay) --------
    //   [16B msgId][1B ttl][1B destCount][32B × dest][inner frame]

    private val seenRelay = SharedCollections.set()

    private fun hexToBytes32(hex: String): ByteArray? = HavenKeys.hexToBytes32(hex)
    private fun bytesToHex(b: ByteArray): String = HavenKeys.bytesToHex(b)

    /** Originate a live frame-9 forward of [inner] to [dests] via up to 3 adopted internet relays. */
    private fun originateRelayInternet(dests: List<String>, inner: ByteArray) {
        val destBytes = dests.mapNotNull { hexToBytes32(it) }
        if (destBytes.isEmpty()) return
        val msgId = ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }
        seenRelay.add(bytesToHex(msgId))   // don't reprocess our own
        if (seenRelay.size > 2000) seenRelay.clear()
        val out = java.io.ByteArrayOutputStream()
        out.write(msgId); out.write(4); out.write(minOf(destBytes.size, 255))
        for (d in destBytes.take(255)) out.write(d)
        out.write(inner)
        val p = out.toByteArray()
        val mineAcct = nodeIdHex.lowercase()
        val mineDev = runCatching { social.myDeviceNodeHex() }.getOrDefault("").lowercase()
        var sent = 0
        for (relayHex in relayNodes.values.flatten().distinct()) {
            val h = relayHex.lowercase()
            if (h.startsWith("s3:") || h == mineAcct || h == mineDev) continue
            sendFrame(Wire.RELAY, p, relayHex)
            if (++sent >= 3) break
        }
    }

    /** Frame-9 mesh relay: process the inner frame if we're a destination, and forward it onward
     *  to the other destinations (we may be the relay host the sender hopped through). */
    private fun handleRelay(body: ByteArray, viaNearby: Boolean) {
        if (body.size < 18) return
        val key = bytesToHex(body.copyOfRange(0, 16))
        if (!seenRelay.add(key)) return   // dedup / loop protection
        if (seenRelay.size > 2000) { seenRelay.clear(); seenRelay.add(key) }
        val ttl = body[16].toInt() and 0xFF
        val destCount = body[17].toInt() and 0xFF
        var off = 18
        if (body.size < off + destCount * 32) return
        val dests = ArrayList<String>(destCount)
        repeat(destCount) {
            dests.add(bytesToHex(body.copyOfRange(off, off + 32)))
            off += 32
        }
        val inner = body.copyOfRange(off, body.size)
        if (inner.isEmpty()) return
        val meAcct = nodeIdHex.lowercase()
        val meDev = runCatching { social.myDeviceNodeHex() }.getOrDefault("").lowercase()
        if (dests.any { it.lowercase() == meAcct || it.lowercase() == meDev }) onInbound(inner, viaNearby)
        if (ttl <= 0) return
        val n = node ?: return
        for (dest in dests) {
            val d = dest.lowercase()
            if (d == meAcct || d == meDev) continue
            scope.launch { runCatching { n.sendToNode(dest, inner) } }
        }
    }

    /** Outcome of ingesting one HELLO. [consumed] = true when the hello was APPLIED or
     *  deliberately dropped — safe for a mailbox caller to mark its slot seen. False means NOT
     *  applied (held for connection approval, transient engine failure): the mailbox slot must
     *  stay UNCLAIMED so a later poll retries — once the gate clears (user approves, contacts
     *  converge) the SAME slot re-processes and the circle grant riding it finally applies.
     *  Marking held hellos seen is exactly how the E2E stub's circle invite evaporated: claimed
     *  at fetch, quarantined at the approval gate, seen forever. [why] feeds the one-line claim
     *  log in pollMailbox (iOS pullMailbox parity). */
    private data class HelloOutcome(val consumed: Boolean, val why: String)

    private fun handleHello(payload: ByteArray, viaNearby: Boolean = false, senderDevice: String? = null): HelloOutcome {
        relayScope.invalidate()   // a contact may be new: who counts as a friend's relay changes with it
        noteKeylessScope()        // …and what a key-less circle may be guessed onto changes with it too
        val hello = Wire.parseHello(payload) ?: return HelloOutcome(true, "malformed")
        val idHex = nodeHex(hello.bundle)
        if (blocked.contains(idHex)) return HelloOutcome(true, "blocked")   // a blocked node can't handshake back in
        // A hello delivered DIRECTLY teaches us the sender's dialable device id for this account —
        // the reply-path bootstrap (their signed roster supersedes; a wrong hint only misroutes
        // sealed frames, same trust model as invite-link hints).
        if (senderDevice != null && senderDevice.length == 64 && !senderDevice.equals(idHex, ignoreCase = true)) {
            recordDeviceHints(idHex, listOf(senderDevice))
        }
        // A LIVE-lane hello (or a brand-new contact's) is fresh evidence they're reachable: drop any
        // dial backoff armed while they weren't. An old mailbox hello from a known contact is not.
        if (senderDevice != null || contacts.none { it.idHex.equals(idHex, ignoreCase = true) }) {
            forgiveDials(idHex, listOfNotNull(senderDevice))
        }
        val actualVerify = runCatching { social.bundleVerificationHex(hello.bundle) }.getOrNull()
            ?: return HelloOutcome(true, "malformed")
        val name = runCatching { social.verifyProfile(hello.bundle, hello.signedProfile) }.getOrNull() ?: "Someone"
        // Capture the full profile card (avatar + emoji) so the feed/people/story-tray show real photos.
        runCatching { social.verifyProfileCard(hello.bundle, hello.signedProfile) }.getOrNull()
            ?.let { AvatarStore.put(idHex, it.avatar, it.emoji) }

        // DM circles encode both full node ids — only those two may ever join (MITM/contamination guard).
        if (hello.circleId.startsWith("dm:") && !dmAllows(hello.circleId, idHex)) return HelloOutcome(true, "dm-third-party")
        // A member you explicitly removed from THIS circle must NOT auto-rejoin on their handshake
        // (parity with iOS). A removed person keeps broadcasting Hellos — they don't know they're gone —
        // and without this guard the "already a contact" branch below silently re-added them to the very
        // circle you removed them from, so the removal never stuck. A deliberate re-add clears the
        // tombstone (addToCircle), so this only blocks the unsolicited rejoin.
        // ...but silently DROPPING it made a removal permanent AND mutual. Clearing the tombstone
        // only ever happens on YOUR side when YOU re-add them, so once two people had removed each
        // other neither could reconnect by any route: their deliberate request died on your
        // tombstone, yours died on theirs, and both sides just saw "waiting" forever. Ask instead
        // of dropping — consent is still required, nothing auto-rejoins, and approving clears the
        // tombstone. Proximity and DM hellos keep dropping: neither is a deliberate request.
        if (isRemovedFromCircle(hello.circleId, idHex)) {
            if (viaNearby || hello.circleId.startsWith("dm:")) return HelloOutcome(true, "removed-from-circle")
            if (requestIgnored(idHex)) return HelloOutcome(true, "ignored")
            scope.launch(Dispatchers.Main) {
                holdRequest(PendingRequest(idHex, name, actualVerify, hello.bundle, hello.circleId, hello.circleName))
            }
            // NOT consumed — the circle grant must survive until the user decides (stranger parity).
            return HelloOutcome(false, "removed-needs-approval")
        }
        // A verified Hello forms the circle on our side if we don't have it yet (matches iOS).
        val isNewCircle = hello.circleId != DEFAULT_CIRCLE && !hello.circleId.startsWith("dm:") &&
            runCatching { social.circles() }.getOrDefault(emptyList()).none { it.id == hello.circleId }
        runCatching { social.createCircle(hello.circleId, hello.circleName) }
        // App-layer activity row: being added to a circle has no engine event to reduce.
        if (isNewCircle) ActivityStore.noteCircleAdd(hello.circleId, hello.circleName)
        // §5 — a dm: circle formed inbound is a live lane too (re-applied on launch by applyCryptoSwitches).
        if (hello.circleId.startsWith("dm:")) runCatching { social.setCircleLiveLane(hello.circleId, true) }

        val expected = initiated[idHex]
        if (expected != null) {
            // We scanned them first — auto-accept iff the bundle hash matches what the QR promised.
            if (expected.isNotEmpty() && expected != actualVerify) {
                Log.w(TAG, "verify mismatch for ${idHex.take(8)} — dropping (possible MITM)")
                return HelloOutcome(true, "verify-mismatch")   // deliberate drop — the QR promise is firm
            }
            acceptContact(hello.circleId, hello.bundle, idHex, name, actualVerify, helloBack = true)
            forgetInitiated(idHex)
            return HelloOutcome(true, "applied")
        }
        if (contacts.any { it.idHex == idHex }) {
            // Already a contact (e.g. their Hello-back) — make sure their bundle is in the circle.
            // This is also where a formerly-HELD hello lands after approval: the retained mailbox
            // slot re-processes and the ORIGINAL circle grant it carries applies right here.
            if (runCatching { social.addContactBundle(hello.circleId, hello.bundle) }.isFailure) {
                return HelloOutcome(false, "engine-add-failed")   // transient — leave the slot for the next poll
            }
            return HelloOutcome(true, "applied")
        }
        // A hello carrying a DEVICE bundle of an account we ALREADY know is not a new person. A linked
        // (seedless) device signs with its own key and carries its OWN bundle, so without this it lands
        // as a SECOND contact for someone we're already connected to: a connection request from an
        // identity we're already connected to, which — once accepted — shows as "Someone" and is never
        // online, because a contact record built from a device id names no account to route to.
        //
        // The device→account mapping comes from their ACCOUNT-SIGNED roster (verify_devroster), so a
        // stranger cannot claim to be somebody's device; an unknown device id maps to nothing and still
        // takes the normal approval path below. iOS parity.
        val ownerAccount = runCatching { social.accountForDevice(idHex) }.getOrNull()?.lowercase()
        if (ownerAccount != null && !ownerAccount.equals(idHex, ignoreCase = true)) {
            recordDeviceHints(ownerAccount, listOf(idHex))
            Log.i(TAG, "hello from ${idHex.take(8)} is a DEVICE of known account ${ownerAccount.take(8)} — recorded as their device, not a new contact")
            return HelloOutcome(true, "known-device")
        }
        // ENGINE-KNOWN MEMBER: the ENGINE already lists this account in one of my circles — an
        // established relationship (I invited or approved them, possibly on a linked device before
        // the contacts list converged, or the list lagged a restore). They are not "someone new":
        // re-gating them as a stranger strands every hello they send — the circle grant riding the
        // hello was quarantined as a pending request nobody acted on, and the circle never formed.
        // Same principle as the device-of-known-account rule above, at account level. Adopt the
        // contact record and continue the normal handshake. A contact the user explicitly REMOVED
        // (LWW tombstone) still takes the approval path. (iOS handleHello parity.)
        val engineKnows = !ContactRemovals.isRemoved(idHex) &&
            runCatching { social.circles() }.getOrDefault(emptyList()).any { c ->
                runCatching { social.contactNodeIds(c.id) }.getOrDefault(emptyList())
                    .any { it.equals(idHex, ignoreCase = true) }
            }
        if (engineKnows) {
            Log.i(TAG, "hello from ${idHex.take(8)} is an engine-known circle member — adopted as contact, handshake continues")
            acceptContact(hello.circleId, hello.bundle, idHex, name, actualVerify, helloBack = true)
            return HelloOutcome(true, "applied")
        }
        // Unknown sender on a non-DM circle → a request to approve — UNLESS it merely arrived over the
        // proximity mesh (nearby ≠ intent to connect; that flooded the user with spurious requests).
        if (viaNearby) return HelloOutcome(true, "nearby-stranger")
        if (requestIgnored(idHex)) return HelloOutcome(true, "ignored")
        if (!hello.circleId.startsWith("dm:")) {
            scope.launch(Dispatchers.Main) {
                holdRequest(PendingRequest(idHex, name, actualVerify, hello.bundle, hello.circleId, hello.circleName))
            }
        }
        // NOT consumed: the circle grant this hello carries must survive until the user decides.
        // Approval re-processes the retained mailbox slot on the next poll (the already-a-contact
        // branch above) and applies the ORIGINAL grant; a dm: stranger holds the same way until
        // they become a contact. Marking held hellos seen is how invites used to evaporate.
        return HelloOutcome(false, "held-for-approval")
    }

    // ---- DMs (a DM is a private 2-person circle, id encodes both node ids) ----------------

    /** Deterministic DM circle id — identical on both sides (full sorted node ids). */
    fun dmCircleId(idHex: String): String = HavenKeys.dmCircleId(nodeIdHex, idHex)

    private fun dmAllows(circleId: String, nodeHex: String): Boolean = HavenKeys.dmAllows(circleId, nodeHex)

    /** Open (or create) a DM with a known contact; returns the dm circle id. */
    fun startDm(contact: Contact): String {
        val id = dmCircleId(contact.idHex)
        CircleDeletion.markRecreated(id)   // re-opening a DM lifts any prior deletion (LWW)
        runCatching { social.createCircle(id, contact.name) }
        runCatching { social.addExistingToCircle(id, contact.idHex) }
        runCatching { social.setCircleLiveLane(id, true) }   // §5 — dm: circle → per-message forward secrecy
        persist()
        sendHello(id, contact.idHex)
        selfSyncNudge()   // the new DM (+ any lifted deletion) appears on my other devices in seconds
        return id
    }

    /**
     * Matrix QA: if the driver staged `files/qa-peer-bundle.bin` (+ optional name), add that peer
     * as a contact so reverse posts/stories/DMs/media can open without a live HELLO dial.
     */
    private fun ingestQaPeerBundle() {
        if (!BuildConfig.DEBUG) return
        val f = java.io.File(appContext.filesDir, "qa-peer-bundle.bin")
        if (!f.isFile || f.length() == 0L) return
        val bundle = f.readBytes()
        val name = java.io.File(appContext.filesDir, "qa-peer-name.txt")
            .takeIf { it.isFile }?.readText()?.trim().orEmpty().ifBlank { "SimPeer" }
        val hex = runCatching { social.addContactBundle(DEFAULT_CIRCLE, bundle) }.getOrNull()
        if (hex.isNullOrEmpty()) {
            Log.w("HavenQA", "qa-peer-bundle addContactBundle failed")
            return
        }
        // Surface in the contacts list with a friendly name when possible.
        runCatching {
            val c = contacts.firstOrNull { it.idHex.equals(hex, ignoreCase = true) }
            if (c != null && name.isNotEmpty()) {
                // Profile name often arrives via signed card later; log for the matrix driver.
            }
        }
        Log.i("HavenQA", "qa-peer-bundle ingested hex=${hex.take(12)} name=$name")
        // One-shot: avoid re-adding every launch if the peer re-seals.
        f.delete()
    }

    /** Deterministic GROUP-DM circle id — sorted full node ids of every member (me + others), so the
     *  same set of people always maps to the same thread on every device. */
    fun groupDMCircleId(otherHexes: List<String>): String = HavenKeys.groupDmCircleId(nodeIdHex, otherHexes)

    /** The member node ids encoded in a dm: circle id (includes me). */
    fun dmMemberHexes(circleId: String): List<String> = HavenKeys.dmMemberHexes(circleId)

    /** A friendly title for a dm thread: the OTHER members' display names, joined. */
    fun dmPartnerName(circleId: String): String {
        val others = dmMemberHexes(circleId).filter { it != nodeIdHex.lowercase() }
        if (others.isEmpty()) return "You"
        return others.joinToString(", ") { hex -> displayName(hex.take(8)) }
    }

    /** Existing GROUP-DM threads (dm: circles with 3+ members) as (circleId, title) for the thread list. */
    fun groupDmThreads(): List<Pair<String, String>> =
        runCatching { social.circles() }.getOrDefault(emptyList())
            .filter { it.id.startsWith("dm:") && dmMemberHexes(it.id).size > 2 }
            .map { it.id to dmPartnerName(it.id) }

    /** Newest message time (ms) in a DM circle, honoring the cleared-before watermark; 0 if empty. */
    fun lastActivity(circleId: String): ULong =
        messages(circleId).maxOfOrNull { it.createdAt } ?: 0UL

    /** Open (or create) a GROUP DM with 2+ contacts; returns the dm circle id. */
    fun startGroupDM(contacts: List<Contact>): String {
        if (contacts.size == 1) return startDm(contacts[0])
        val id = groupDMCircleId(contacts.map { it.idHex })
        val title = contacts.joinToString(", ") { it.name }
        CircleDeletion.markRecreated(id)   // re-opening a group DM lifts any prior deletion (LWW)
        runCatching { social.createCircle(id, title) }
        runCatching { social.setCircleLiveLane(id, true) }   // §5 — group dm: circle → live lane
        for (c in contacts) runCatching { social.addExistingToCircle(id, c.idHex) }
        persist()
        for (c in contacts) sendHello(id, c.idHex)
        selfSyncNudge()   // the new group DM appears on my other devices in seconds
        return id
    }

    /** The messages of a circle (a DM thread), oldest→newest for chat display. Hides anything older
     *  than this DM's "cleared before" watermark so re-starting a (deterministic-id) DM shows fresh. */
    fun messages(circleId: String): List<uniffi.haven_ffi.FeedItemFfi> {
        maybePurgeExpiredMedia(circleId)   // really drop expired events + GC their blobs (throttled)
        // Honor this DM's viewer auto-delete window, same as the posts feed (CircleScreen) and iOS
        // (`messages(in:)`). A DM is a Post under a `dm:` circle, so both the sender's disappearing timer
        // and the viewer's retention setting apply; passing `null` here silently exempted DM threads.
        val all = runCatching { social.feed(circleId, nowMs(), CircleSettings.retentionSecs(circleId)) }.getOrDefault(emptyList())
            .sortedBy { it.createdAt }
        val cutoff = dmClearedBefore(circleId) ?: return all
        return all.filter { it.createdAt >= cutoff }
    }

    // ---- DM "cleared before" watermark ------------------------------------------------------------
    // Deleting a DM records now() here (persisted). Because a DM's circle id is deterministic,
    // re-starting/re-syncing it re-fetches the old messages (true network deletion is impossible in
    // P2P); the watermark hides everything from before the clear so a re-started DM shows fresh.
    private val dmPrefs get() = appContext.getSharedPreferences("haven.dm", Context.MODE_PRIVATE)

    /** Inbound messages in a DM newer than its READ watermark (see [DmRead]) — the row badge count. */
    fun unreadMessages(circleId: String): Int {
        val wm = DmRead.watermark(circleId)
        return messages(circleId).count { !it.isMe && !it.unsent && it.createdAt > wm }
    }

    /** The user is viewing a DM thread: advance its read watermark past the newest visible message
     *  (clears its badge here and, via self-sync, on the user's other devices). */
    fun markThreadRead(circleId: String) {
        // The newest time is an engine feed decode — never on main (the thread view calls this
        // from composition effects). The watermark itself is applied back on main.
        if (onMainThread()) {
            scope.launch {
                val newest = messages(circleId).maxOfOrNull { it.createdAt } ?: 0UL
                withContext(Dispatchers.Main) { DmRead.markRead(circleId, newest) }
            }
            return
        }
        DmRead.markRead(circleId, messages(circleId).maxOfOrNull { it.createdAt } ?: 0UL)
    }

    /** Messages-tab badge: the number of CONVERSATIONS with unread messages. Watermark-based, not a
     *  session counter — it survives relaunch and clears only as threads are actually read. */
    fun unreadDmConversations(): Int =
        runCatching { social.circles() }.getOrDefault(emptyList())
            .count { it.id.startsWith("dm:") && unreadMessages(it.id) > 0 }

    /** The "cleared before" watermark (ms) for a DM circle, or null if never cleared. */
    fun dmClearedBefore(circleId: String): ULong? {
        val v = dmPrefs.getLong("cleared.$circleId", -1L)
        return if (v < 0L) null else v.toULong()
    }

    private fun clearDmBefore(circleId: String) {
        dmPrefs.edit().putLong("cleared.$circleId", nowMs().toLong()).apply()
    }

    /** True if [circleId] is a GROUP dm (3+ members including me), for per-message sender labels. */
    fun isGroupDm(circleId: String): Boolean =
        circleId.startsWith("dm:") && dmMemberHexes(circleId).size > 2

    /** Delete a whole DM conversation locally: watermark it (so re-syncing/re-starting won't restore
     *  the old thread) and leave the circle. */
    fun deleteConversation(circleId: String) {
        if (!circleId.startsWith("dm:")) return
        clearDmBefore(circleId)
        CircleDeletion.markDeleted(circleId)   // LWW tombstone so a sibling can't restore the deleted DM
        runCatching { social.leaveCircle(circleId) }
        if (activeCircle.value == circleId) activeCircle.value = DEFAULT_CIRCLE
        persist(); bumpCircles(); scope.launch(Dispatchers.Main) { feedVersion.value++ }
        selfSyncNudge()   // the deletion tombstone travels now, before a sibling can re-broadcast the DM
        // No share tile for a conversation that's gone. Guarded: this can run before `init` on a
        // sync-driven path, and `appContext` is lateinit.
        runCatching { ShareShortcuts.remove(appContext, circleId) }
    }

    /** Send a text DM into a circle and deliver it to the partner. */
    fun sendDm(circleId: String, body: String, media: List<String> = emptyList(),
               music: uniffi.haven_ffi.TrackRefFfi? = null, retentionSecs: ULong? = null) {
        if (body.isBlank() && media.isEmpty() && music == null) return
        if (authorOffMain { sendDm(circleId, body, media, music, retentionSecs) }) return
        val withThumbs = withPreviewMarkers(withThumbMarkers(media))
        val ts = nowMs()
        // retentionSecs != null → a disappearing message (auto-expires in the feed reducer, iOS parity).
        val env = runCatching {
            social.post(circleId, CircleEmojiStore.rewrite(circleId, body), withThumbs, music, retentionSecs, false, false, ts)
        }.getOrNull() ?: return
        // The engine derives event ids internally (BLAKE3 at author time) — read back the id of the
        // message just created so the sealed banner's `p` deep-link opens THIS thread entry (Apple
        // FeedStore.sendMessage parity). Best-effort: null keeps the legacy circle route.
        val postId = runCatching { social.lastAuthoredEventId(circleId, ts) }.getOrNull()
        // UPLOAD BEFORE BROADCAST (Apple parity): queue the media for the relay BEFORE the event
        // goes out, so receivers' first relay lookup races a running upload rather than one that has
        // not started — and they are not driven to ask this phone for the bytes directly.
        val held = holdIfUnwatchable(circleId, postId, env, body, withThumbs, story = false)
        enqueueAuthoredMedia(circleId, withThumbs)   // priority lane, thumbs first
        afterAuthor(circleId, env,
            PushBanner.forPost(circleId, circleName(circleId), body, withThumbs, story = false, postId = postId),
            mineOnly = held, media = withThumbs)
        // Sending into a thread is what makes it "recent" — republish so the Direct Share row is
        // ordered by the conversations the user is actually in.
        runCatching { ShareShortcuts.refresh(appContext) }
    }

    /**
     * Reply to someone's story → opens a DM with them and attaches a STORY DEEP LINK (not a
     * resealed media copy). The bubble renders a tall framed crop and opens the real story viewer;
     * when the story expires the card becomes "Story expired" unless the author kept it. Parity
     * with Apple `Stories.sendReply` and with "Message the author" on a post.
     *
     * [storyPostId] is the event id; [storyCircleId] is where the story lives (default circle for
     * tray stories). Returns the DM circle id.
     */
    fun replyToStory(
        authorShort: String,
        storyMediaRef: String?,
        text: String,
        storyPostId: String? = null,
        storyCircleId: String = DEFAULT_CIRCLE,
    ): String? {
        val contact = contacts.firstOrNull { it.idHex.startsWith(authorShort) } ?: return null
        val dmCircle = startDm(contact)
        val link = storyPostId?.takeIf { it.isNotEmpty() }?.let { DeepLink.storyUrl(storyCircleId, it) }
        val body = if (link != null) {
            if (text.isBlank()) link else "$text\n$link"
        } else {
            // Legacy fallback if a caller has no post id: reseal media so the author still sees
            // which story (pre-1.4.5 clients / incomplete callers).
            text
        }
        val media = if (link == null && storyMediaRef != null) {
            LocalMedia.loadAnyCircle(storyMediaRef)?.let {
                listOf(LocalMedia.store(dmCircle, it, isVideo = LocalMedia.isVideo(storyMediaRef)))
            } ?: emptyList()
        } else emptyList()
        sendDm(dmCircle, body, media)
        return dmCircle
    }

    /**
     * DM a post's author ABOUT that post, from the post's ⋯ menu — opens (or reuses) the DM and
     * STAGES a draft referencing the post. Sends nothing.
     *
     * It used to re-seal the post's media into the DM circle and send it immediately, which
     * published a message the user had not written yet. Referencing a post is the start of a
     * message, not one. The reference is the post's LINK: a draft that re-seals a whole video into
     * the DM does that work before the user has decided to send anything, and the link opens the
     * real post — media and all — for anyone already in the circle. (The link is a pointer, not a
     * capability; see [DeepLink].)
     *
     * Returns the DM circle id, or null if the author isn't a contact we hold. The caller routes to
     * the Messages surface — NOT [setActiveCircle], which points the CIRCLE selector at a `dm:` id
     * and drops the user into the feed layout instead of the conversation.
     */
    fun messageAuthor(authorShort: String, circleId: String, postId: String): String? {
        val contact = contacts.firstOrNull { it.idHex.startsWith(authorShort) } ?: return null
        val dmCircle = startDm(contact)
        DeepLink.postUrl(circleId, postId)?.let { DmDrafts.stage(dmCircle, it) }
        return dmCircle
    }

    /** [senderDevice] = the authenticated transport id this frame arrived from (null for nearby /
     *  relay-unwrapped frames), used to tell a CONTACT's delivery apart from one of my own devices'. */
    private fun handleEvent(payload: ByteArray, senderDevice: String? = null, viaNearby: Boolean = false) {
        val ev = Wire.parseEvent(payload) ?: return
        // Did this come from one of MY devices? Those already have it. Do NOT treat viaNearby as
        // own-device: Multipeer also carries CONTACT content when a friend is in the room, and
        // suppressing fan-out there left my other linked devices (off-mesh) without the event.
        // Loop safety is `receive` returning true only for NEW events.
        val mineAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase()
        val mineDev = runCatching { social.myDeviceNodeHex() }.getOrNull()?.lowercase()
        val fromOwnDevice = senderDevice?.let { s ->
            val l = s.lowercase()
            l == mineAcct || l == mineDev || myOtherDeviceTargets().any { it == l }
        } ?: false
        val changed = runCatching { social.receive(ev.circleId, ev.envelope) }.getOrDefault(false)
        if (changed) {
            QaPerf.noteInboundChange("live c=${ev.circleId.take(10)}")
            // FAN OUT to my other devices. A sender dials the device ids ITS copy of my roster
            // resolves — often just one — so a DM delivered straight to my tablet never reached my
            // phone. The send path has always done this for my OWN posts; the receive path must for
            // CONTACT posts too. Volume is bounded by real new-event traffic.
            // A roster REPEAT (every hello reply resends one) is already on my other devices:
            // no fan-out, no push — it was a steady silent-push stream (RosterEcho).
            if (!fromOwnDevice && !RosterEcho.isRepeatRoster(ev.envelope)) {
                liveDeliverToMyDevices(Wire.EVENT, payload)
                // …and a silent push with the inline envelope for my POCKETED devices — live
                // delivery only reaches siblings that are online right now (iOS parity).
                pushSyncSelf(ev.envelope)
                // Internet/relay only: Multipeer already flooded the local mesh. Sealed — only
                // circle members + my own devices open it; helps a Multipeer sibling that has no
                // good internet path to the same mailbox.
                if (!viaNearby && NearbyTransport.active) {
                    NearbyTransport.broadcast(Wire.frame(Wire.EVENT, payload))
                }
            }
            bumpActivity()   // a live event arrived → keep sync tight while the conversation is active
            persist()
            scope.launch(Dispatchers.Main) { feedVersion.value++ }
            requestMissingMedia()   // fetch any photos/videos the new post references
            notifyInbound(ev.circleId)
            ActivityStore.poke(social)   // fresh rows for the bell (debounced engine reduce)
        }
    }

    /** Post a local notification for new inbound content when the app isn't foreground.
     *  Guarded two ways (this fired on ANY changed envelope — history backfill, epoch-rotation
     *  re-seals, key commits — so the same "new message" notified again and again):
     *  1. FRESH only — the circle's newest inbound item must be < 10 min old; an old message
     *     resurfacing is never worth a banner.
     *  2. Deduped on the newest item's id, PERSISTED — one banner per actual message, across
     *     relaunches and across however many envelopes/relays re-deliver it. */
    private fun notifyInbound(circleId: String) {
        if (isForeground) return
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        val newest = AlertHold.newest(feed.filter { !it.isMe }, { it.createdAt }, { it.unsent }) {
            alreadyNotified(it.authorShort, "$circleId:${it.id}")
        } ?: return
        // A DM may land long after it was sent (fresh install, offline stretch): see InboundNotifyPolicy.
        if (InboundNotifyPolicy.isStale(circleId, newest.createdAt.toLong(), nowMs().toLong())) return
        val key = "$circleId:${newest.id}"
        if (alreadyNotified(newest.authorShort, key) || !heldAlerts.add(key)) return
        // Only a current member of this circle (not blocked) may be NAMED on a banner. Anyone else, or an
        // unreadable member list, gets the generic banner: no name, no text, no tap route, no prefetch.
        val members = runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())
        if (!NotifyAuthor.mayName(newest.authorShort, members, blocked.toList())) {
            heldAlerts.remove(key)
            if (markNotified(newest.authorShort, key))
                Notifications.notify(appContext, title = "Haven", body = "New activity", deepLink = null)
            return
        }
        // FETCH-BEFORE-NOTIFY: kick the message's media fetches (poster/thumb first, data-saver
        // rules), then hold the banner until there is something of each picture to look at
        // ([AlertHold], bounded). Covers both the FGS ingest path (handleEvent → here) and the
        // SyncWorker poll, which waits for held banners before it lets the process go.
        run {
            val saver = runCatching { ProfileStore.get(appContext).dataSaverActive }.getOrDefault(false)
            val wanted = if (saver) MediaVariants.dataSaverPrefetchRefs(newest.media) else newest.media
            // Previews lead. A preview ref is named only INSIDE its `preview:` marker and is never
            // listed in item.media, so without this nothing ever asks for it — a satellite post
            // arrives pointing at 8 KB the receiver never requests. iOS parity.
            val ordered = MediaVariants.allPreviews(newest.media) +
                MediaVariants.allThumbs(newest.media) +
                newest.media.mapNotNull { MediaVariants.parsePoster(it)?.second } + wanted
            for (ref in ordered.distinct()) {
                if (!LocalMedia.isSynthetic(ref) && !LocalMedia.has(ref) &&
                    !EvictedMediaStore.contains(ref) && !unopenableMedia.contains(ref)) {
                    enqueueRestore(circleId, ref)
                }
            }
        }
        val looks = AlertHold.firstLooks(newest.media, videoStills = true).filter { any ->
            any.none { EvictedMediaStore.contains(it) } && any.any { !unopenableMedia.contains(it) }
        }
        if (AlertHold.ready(looks) { LocalMedia.has(it) }) {
            heldAlerts.remove(key)
            postInbound(circleId, newest.id)
            return
        }
        rememberHeldAlert(circleId, true)   // a process death during the wait must not lose the banner
        val job = scope.launch {
            try {
                AlertHold.wait(null, looks) { LocalMedia.has(it) }
                heldAlerts.remove(key)
                postInbound(circleId, newest.id)
                rememberHeldAlert(circleId, false)
            } finally { heldAlerts.remove(key) }
        }
        heldAlertJobs.add(job)
        job.invokeOnCompletion { heldAlertJobs.remove(job) }
    }

    /** Banners being held for their pictures ([AlertHold]): the item keys, and the jobs a background
     *  worker waits for. */
    private val heldAlerts = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private val heldAlertJobs = java.util.concurrent.ConcurrentHashMap.newKeySet<kotlinx.coroutines.Job>()

    /** Wait for every held banner to be shown (each is bounded by [AlertHold.holdMs]). */
    suspend fun settleHeldAlerts() { heldAlertJobs.toList().joinAll() }

    /** The circles with a banner on hold, on disk: a killed process shows it on its next poll. */
    private fun rememberHeldAlert(circleId: String, held: Boolean) = synchronized(notifiedLock) {
        val np = notifiedPrefs()
        val now = np.getStringSet("heldAlerts", null)?.toSet() ?: emptySet()
        val next = if (held) now + circleId else now - circleId
        if (next != now) np.edit().putStringSet("heldAlerts", next).apply()
    }

    private val heldAlertsResumed = java.util.concurrent.atomic.AtomicBoolean(false)
    private fun resumeHeldAlerts() {
        if (!heldAlertsResumed.compareAndSet(false, true)) return
        val waiting = synchronized(notifiedLock) { notifiedPrefs().getStringSet("heldAlerts", null)?.toSet() ?: emptySet() }
        for (circleId in waiting) {
            rememberHeldAlert(circleId, false)
            notifyInbound(circleId)
        }
    }

    /** Show the banner for one inbound item, unless the app was opened while it waited. */
    private fun postInbound(circleId: String, itemId: String) {
        if (isForeground) return
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        val newest = feed.firstOrNull { it.id == itemId && !it.isMe && !it.unsent } ?: return
        if (!markNotified(newest.authorShort, "$circleId:${newest.id}")) return
        // Kind-aware copy (parity with Apple PushBanner / desktop notify_circle). A reaction or
        // story must never say "Someone posted in your circle".
        val circleName = runCatching { social.circles() }.getOrDefault(emptyList())
            .firstOrNull { it.id == circleId }?.name ?: "your circle"
        val authorName = displayName(newest.authorShort).ifEmpty { "Someone" }
        val media = newest.media
        val copy = when {
            newest.story -> PushBanner.forPost(circleId, circleName, newest.body, media, story = true)
            // Pure reaction bumps often leave body empty with a reaction list on the item.
            newest.body.isBlank() && newest.reactions.isNotEmpty() && media.isEmpty() -> {
                val e = newest.reactions.firstOrNull()?.emoji.orEmpty()
                PushBanner.forReaction(e, circleId)
            }
            else -> PushBanner.forPost(circleId, circleName, newest.body, media, story = false)
        }
        val detail = runCatching { ProfileStore.get(appContext).notificationDetail }.getOrDefault("full")
        val locked = CircleLock.hidesContent(circleId)
        // Tap-target: a DM opens its Messages THREAD; a circle post/story opens the exact post
        // (Apple DeepLink.interactionLink parity). Routed through MainActivity.handleShare, so
        // one route table — and the circle-lock rules — govern links from every source.
        val link = DeepLink.interactionLink(circleId, newest.id)
        // Android Auto: a plain inbound DM at Full previews, in an unlocked circle, becomes a
        // MessagingStyle conversation notification (the only thing the car reads). Everything else —
        // and every private/minimal/locked case — stays an ordinary banner the car never shows.
        val plan = CarMessaging.plan(
            CarMessaging.Input(
                circleId = circleId,
                kind = copy.kind,
                locked = locked,
                detail = detail,
                carEnabled = runCatching { ProfileStore.get(appContext).androidAutoMessages }.getOrDefault(false),
                title = dmPartnerName(circleId),
                messages = if (circleId.startsWith("dm:")) unreadInboundMessages(circleId, feed) else emptyList(),
            ),
        )
        Log.i(TAG, "notify-plan circle=${circleId.take(12)} kind=${copy.kind} locked=$locked detail=$detail unreadMsgs=" +
            "${if (circleId.startsWith("dm:")) unreadInboundMessages(circleId, feed).size else -1} → ${plan::class.simpleName}")
        if (plan is CarMessaging.Plan.Messaging) {
            CarNotifications.post(appContext, plan, link)
            return
        }
        // A locked circle's banner never carries its sender or text, whatever the preview setting
        // (iOS NotificationPayload.redactIfLocked parity: "Haven" / "New activity in a locked circle").
        val (useName, body) = if (locked) false to CarMessaging.LOCKED_BODY
        else PushBanner.displayBody(copy.body, copy.privateBody, copy.kind, detail)
        Notifications.notify(
            appContext,
            title = if (useName) authorName else "Haven",
            body = body,
            deepLink = link,
        )
    }

    /** The unread inbound DM messages of [circleId] (oldest first, newest included) as car-ready
     *  messages. Unread = newer than the thread's read watermark; text via [PushBanner] so a photo
     *  or voice note reads as "Sent a photo" instead of nothing. Stories and pure reactions are
     *  not messages and never appear. */
    private fun unreadInboundMessages(
        circleId: String, feed: List<uniffi.haven_ffi.FeedItemFfi>,
    ): List<CarMessaging.Msg> {
        val mark = runCatching { DmRead.watermark(circleId) }.getOrDefault(0UL)
        val name = circleName(circleId)
        return feed.asSequence()
            .filter { !it.isMe && !it.story && !it.unsent && it.createdAt > mark }
            .filter { it.body.isNotBlank() || it.media.isNotEmpty() }
            .sortedBy { it.createdAt }
            .toList()
            .takeLast(CarMessaging.MAX_MESSAGES)
            .map { item ->
                val hex = contacts.firstOrNull { it.idHex.startsWith(item.authorShort) }?.idHex ?: item.authorShort
                CarMessaging.Msg(
                    senderKey = hex,
                    senderName = displayName(item.authorShort).ifEmpty { "Someone" },
                    text = PushBanner.forPost(circleId, name, item.body, item.media, story = false).body,
                    timestampMs = item.createdAt.toLong(),
                )
            }
    }

    private fun alreadyNotified(authorShort: String, key: String): Boolean = synchronized(notifiedLock) {
        val window = notifiedWindow ?: SeenWindow.decode(notifiedPrefs().getString("notifiedWindow", null)).also { notifiedWindow = it }
        window.contains(SeenWindow.LEGACY_SENDER, key) || window.contains(authorShort.ifEmpty { "unknown" }, key)
    }

    /** Record a notification dedupe key for [authorShort]; false if already notified. Persisted as a
     *  bounded per-sender window ([SeenWindow]): the recency guard above stops ancient items, this stops
     *  repeats, and a flood from one sender cannot evict another sender's entries. */
    private fun markNotified(authorShort: String, key: String): Boolean = synchronized(notifiedLock) {
        val np = notifiedPrefs()
        val window = notifiedWindow ?: SeenWindow.decode(np.getString("notifiedWindow", null)).also { notifiedWindow = it }
        // An id carried over from the old flat set is a repeat whoever the sender is.
        if (window.contains(SeenWindow.LEGACY_SENDER, key)) return false
        if (!window.admit(authorShort.ifEmpty { "unknown" }, key)) return false
        np.edit().putString("notifiedWindow", window.encode()).apply()
        return true
    }
    private var notifiedWindow: SeenWindow? = null

    /**
     * The notification dedupe set lives in its OWN file. It is up to 800 "circle:post" keys (tens of
     * KB), and in `haven.contacts` it was rewritten + fsynced along with every relay-table, invite or
     * contact save — and those are what `QueuedWork.waitToFinish()` drains on main at each service
     * start / activity stop (gate-8 ANR). One-time move of the legacy key on first use.
     */
    private val notifiedLock = Any()
    @Volatile private var notifiedMigrated = false
    private fun notifiedPrefs(): android.content.SharedPreferences {
        val np = appContext.getSharedPreferences("haven.notified", Context.MODE_PRIVATE)
        if (!notifiedMigrated) {
            notifiedMigrated = true
            notifiedWindow = null   // re-read from the file this migration may rewrite
            // Oldest layout: the flat id set inside `haven.contacts`; then the flat set in this file. Both
            // move into the per-sender window once, so nothing already notified can notify again.
            val legacy = (prefs.getStringSet("notifiedIds", null) ?: emptySet()) +
                (np.getStringSet("notifiedIds", null) ?: emptySet())
            if (legacy.isNotEmpty() && !np.contains("notifiedWindow")) {
                np.edit().putString("notifiedWindow", SeenWindow.fromLegacy(legacy).encode()).apply()
            }
            if (prefs.contains("notifiedIds")) prefs.edit().remove("notifiedIds").apply()
            if (np.contains("notifiedIds")) np.edit().remove("notifiedIds").apply()
        }
        return np
    }

    // ---- Outbound ------------------------------------------------------------------------

    /** Does this invite carry a ticket, so a request can wait on the inviter's relay until they are back? */
    fun linkCanWait(uri: String): Boolean = friendInviteExtract(uri.trim())
        ?.let { runCatching { uniffi.haven_ffi.friendTicketParse("haven-friend:$it") }.getOrNull() } != null

    /** Begin a connect from a scanned/pasted haven:// invite. */
    fun connectByLink(uri: String): Boolean {
        val trimmed = uri.trim()
        val info = runCatching { parseLink(trimmed) }.getOrNull() ?: return false
        // Scanning an invite is a DELIBERATE add: clear any old removal tombstone, or their hellos
        // stay dropped (handleHello guard) and self-sync re-severs them (re-add never sticks).
        CircleRemovals.remove(DEFAULT_CIRCLE, info.idHex)
        if (ignoredRequests.remove(info.idHex.lowercase()) != null) saveFriendRequests()   // adding them un-ignores them
        runCatching { social.clearCircleRemoval(DEFAULT_CIRCLE, info.idHex) }   // lift the engine tombstone too
        // Store the invite's device-id hints BEFORE the hello, so the very first dial can reach
        // their device (their account id resolves to no node post-device-seed).
        recordDeviceHints(info.idHex, InviteHints.extract(trimmed))
        initiated[info.idHex] = info.verificationHex
        initiatedAt[info.idHex] = System.currentTimeMillis()
        saveInitiated()   // survive the process death Android hands out freely
        // Ticketed invite: park a sealed acceptance on THEIR relays too, so this works even if
        // they're offline for days — the live hello below still wins when both are online.
        friendInviteExtract(trimmed)?.let { friendInviteAccept(it) }
        forgiveDials(info.idHex)   // a deliberate add: dial them now, not after an old backoff
        bumpActivity()
        sendHello(DEFAULT_CIRCLE, info.idHex)
        return true
    }

    // ---- Invite device-id hints (roster-bootstrap bridge) --------------------------------

    /** Device ids learned from a contact's INVITE LINK (`?d=` — see InviteHints). The only dialable
     *  ids for a device-seed friend until their signed roster (frame 27) arrives — which the hint
     *  itself makes possible. Keyed by lowercased account hex; persisted as JSON. */
    private val deviceHints = SharedCollections.map<List<String>>()
    private fun loadDeviceHints() {
        val raw = prefs.getString("deviceHints", null) ?: return
        runCatching {
            val o = org.json.JSONObject(raw)
            for (k in o.keys()) {
                val arr = o.getJSONArray(k)
                deviceHints[k] = (0 until arr.length()).map { arr.getString(it) }
            }
        }
    }
    private fun saveDeviceHints() {
        val o = org.json.JSONObject()
        for ((k, v) in deviceHints) o.put(k, JSONArray(v))
        prefs.edit().putString("deviceHints", o.toString()).apply()
    }
    fun recordDeviceHints(accountHex: String, ids: List<String>) {
        if (ids.isEmpty()) return
        val key = accountHex.lowercase()
        val cur = LinkedHashSet(deviceHints[key] ?: emptyList())
        val before = cur.size
        for (d in ids.map { it.lowercase() }) if (d.length == 64) cur.add(d)
        if (cur.size == before) return   // no-op for already-known hints (fires per hello)
        deviceHints[key] = cur.toList().takeLast(8)
        saveDeviceHints()
    }
    private fun deviceHintsFor(accountHex: String): List<String> =
        deviceHints[accountHex.lowercase()] ?: emptyList()

    // ---- Account device discovery (relay-optional reachability) --------------------------

    /** Publish my account -> device-id mapping to the public directory, so a contact who holds only
     *  my account id can dial one of my devices with NO relay in common. Fire-and-forget; the
     *  publisher re-publishes on its own TTL for as long as the node lives. iOS parity. */
    private fun publishAccountDevices() {
        val n = node ?: return
        scope.launch {
            runCatching { n.publishAccountDevices(social) }
                .onSuccess { if (it.isNotEmpty()) Log.i(TAG, "discovery published devices=${it.size}") }
                .onFailure { Log.w(TAG, "discovery publish failed: ${it.message}") }   // additive - never fatal
        }
    }

    /** Accounts we have asked the directory about recently, so a sync tick does not re-query a
     *  contact who simply has not published (every pre-discovery install - the common case). */
    private val discoveryAskedAt = SharedCollections.map<Long>()

    /** Look up device ids for contacts we have NO way to dial - no signed roster, no invite hint,
     *  just an account id that is not a transport address. Without this such a contact is only
     *  reachable through a relay both sides happen to share; with it, two online devices can find
     *  each other and let iroh hole-punch. Results land in the same hint store the invite `?d=` ids
     *  use - a dial hint, never an authorization. */
    private fun resolveMissingDeviceIds(accounts: List<String>) {
        val n = node ?: return
        val now = System.currentTimeMillis()   // NOT nowMs() — that returns ULong; this map is Long
        val ask = accounts.filter { a ->
            val key = a.lowercase()
            val at = discoveryAskedAt[key]
            if (at != null && now - at < DISCOVERY_RETRY_MS) false else { discoveryAskedAt[key] = now; true }
        }
        if (ask.isEmpty()) return
        scope.launch {
            var learned = false
            for (a in ask) {
                val ids = runCatching { n.resolveAccountDevices(a) }.getOrNull() ?: continue
                if (ids.isEmpty()) continue
                learned = true
                Log.i(TAG, "discovery resolved ${a.take(8)} devices=${ids.size}")
                recordDeviceHints(a, ids)
            }
            // A peer we could not reach a moment ago is reachable NOW. Don't make them wait for the
            // next sync tick and the announce cadence to find that out: sync tight and re-announce our
            // relays immediately, which is exactly what a peer with no relay in common is missing.
            if (learned) {
                bumpActivity()
                reannounceOwnRelay()
                syncWithContacts()
            }
        }
    }

    /** Approve a pending request: add them, persist, and Hello back so they auto-accept us. */
    fun approve(req: PendingRequest) {
        // Approving IS a deliberate re-add — clear any old removal tombstone or their hellos stay
        // dropped (handleHello guard) and self-sync re-severs them on every pass.
        CircleRemovals.remove(DEFAULT_CIRCLE, req.idHex)
        runCatching { social.clearCircleRemoval(DEFAULT_CIRCLE, req.idHex) }   // lift the engine tombstone too
        acceptContact(DEFAULT_CIRCLE, req.bundle, req.idHex, req.name, req.verifyHex, helloBack = true)
        // Apply the ORIGINAL circle grant the held hello carried — approval used to collapse every
        // request to the default circle, so an invite into a named circle never formed it on our
        // side. The retained mailbox slot re-applies the same grant on the next poll (hello claim
        // discipline); doing it here makes approval immediate and covers direct/iroh hellos that
        // have no mailbox slot to retry.
        if (req.circleId != DEFAULT_CIRCLE && !req.circleId.startsWith("dm:")) {
            CircleRemovals.remove(req.circleId, req.idHex)
            runCatching { social.clearCircleRemoval(req.circleId, req.idHex) }
            runCatching { social.createCircle(req.circleId, req.circleName.ifBlank { "Circle" }) }
            if (runCatching { social.addContactBundle(req.circleId, req.bundle) }.isSuccess) {
                sendHello(req.circleId, req.idHex)   // mutual: they learn we accepted the grant
            }
            feedVersion.value++; circlesVersion.value++; persist()
        }
        pending.removeAll { it.idHex == req.idHex }
        saveFriendRequests()
        // If this approval answers a ticketed offline invite, park the grant on my relays so the
        // acceptor completes the friendship whenever they next come online.
        scope.launch { friendInviteNoteApproved(req.idHex) }
        // iOS parity: tight cadence, a fresh dial gate, the relays taught the new member NOW (the
        // 10-min enroll gate otherwise refuses them), my relay re-announced, their roster pull
        // un-gated, a silent wake, and a short fast-poll window while the handshake completes.
        bumpActivity()
        forgiveDials(req.idHex)
        clearRosterPullBackoff(req.idHex)
        lastEnrollMs.clear()
        runCatching { enrollCircleMembers() }
        // …and the relay I HOST in-process, which enrollCircleMembers never dials (our own node):
        // otherwise its allow-list only caught up on the next membership refresh / sync tick and the
        // new friend's first writes bounced 403 until then. iOS parity (approveConnectionNow).
        runCatching { authorizeMembership() }
        runCatching { reannounceOwnRelay() }
        pushWake(req.idHex.lowercase(), null, null, silent = true)
        beginFirstContactFastPoll()
    }

    /** Ignore a request. The other person is told nothing. It used to come straight back — the request
     *  is still parked on the relay, and their app says hello again whenever it runs — so the choice is
     *  remembered for a month, or until they answer a link made after it. */
    fun dismiss(req: PendingRequest) {
        pending.removeAll { it.idHex == req.idHex }
        ignoredRequests[req.idHex.lowercase()] = inviteNow()
        saveFriendRequests()
    }

    // ---- Requests waiting for an answer (kept across restarts) ----------------------------

    /** Account hex → unix seconds I ignored its request. Never leaves this device. */
    private val ignoredRequests = SharedCollections.map<Long>()

    private fun requestIgnored(idHex: String): Boolean =
        ignoredRequests[idHex.lowercase()]?.let { inviteNow() - it < InviteSlots.IGNORE_SECS } == true

    /** Hold a request until it is answered — on disk too. Main thread (it drives the Circle tab). */
    private fun holdRequest(req: PendingRequest) {
        if (requestIgnored(req.idHex) || pending.size >= 200 || pending.any { it.idHex == req.idHex }) return
        pending.add(req)
        saveFriendRequests()
    }

    private fun saveFriendRequests() {
        val arr = org.json.JSONArray()
        for (r in pending.toList().take(50)) arr.put(org.json.JSONObject()
            .put("id", r.idHex).put("n", r.name).put("v", r.verifyHex).put("c", r.circleId).put("cn", r.circleName)
            .put("b", java.util.Base64.getEncoder().encodeToString(r.bundle)))
        val ign = org.json.JSONObject()
        for ((k, at) in ignoredRequests) if (inviteNow() - at < InviteSlots.IGNORE_SECS) ign.put(k, at)
        prefs.edit().putString("friendRequests.pending", arr.toString()).putString("friendRequests.ignored", ign.toString()).apply()
    }

    private fun loadFriendRequests() {
        runCatching {
            val o = org.json.JSONObject(prefs.getString("friendRequests.ignored", "{}") ?: "{}")
            for (k in o.keys()) ignoredRequests[k] = o.getLong(k)
        }
        runCatching {
            val arr = org.json.JSONArray(prefs.getString("friendRequests.pending", "[]") ?: "[]")
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                val id = o.getString("id")
                if (blocked.contains(id) || contacts.any { it.idHex == id } || pending.any { it.idHex == id }) continue
                pending.add(PendingRequest(id, o.getString("n"), o.getString("v"),
                    java.util.Base64.getDecoder().decode(o.getString("b")),
                    o.optString("c", DEFAULT_CIRCLE), o.optString("cn", "")))
            }
        }
    }

    /** Block a node: purge from every circle, drop from contacts, ignore future frames.
     *
     *  Entirely local — a block never leaves the device (audit F1). Deciding you don't want to see
     *  someone is nobody's business but yours; only an explicit report notifies the developer. */
    fun block(idHex: String) {
        runCatching { social.blockMember(idHex) }
        contacts.removeAll { it.idHex == idHex }
        ContactRemovals.markRemoved(idHex)   // LWW contact tombstone so the removal sticks fleet-wide
        pending.removeAll { it.idHex == idHex }
        saveFriendRequests()
        if (blocked.none { it == idHex }) blocked.add(idHex)
        saveContacts(); saveBlocked(); persist()
    }

    /** Remove someone from the current circle WITHOUT blocking them (parity with iOS). */
    fun removeFromCircle(idHex: String) = removeFromCircle(activeCircle.value, idHex)

    /** Remove a member from a SPECIFIC circle (roster management). */
    fun removeFromCircle(circleId: String, idHex: String) {
        // Record the severance so it (a) propagates to our own devices as an explicit removal and
        // (b) survives the additive re-sync (applyLocal won't re-add anyone in CircleRemovals).
        CircleRemovals.add(circleId, idHex)
        runCatching { social.removeFromCircle(circleId, idHex) }
        feedVersion.value++; circlesVersion.value++; persist()
        // Re-lock the relay mailbox to the remaining members so the removed person can no longer
        // pull this circle's future media from the relay. (Already-delivered, locally-cached media
        // can't be clawed back — a fundamental P2P limit — but the epoch key rotates so they can't
        // read anything new.)
        authorizeMembership()
        selfSyncNudge()   // the severance record travels to my other devices now
        // …and every OTHER relay serving the circle loses them too: a relay only ever added
        // members, so a removed friend kept listing this circle's mailbox wherever they had been
        // enrolled. Only the creator may shrink the set (the relay checks) — owned circles only.
        if (circleId.startsWith("c1")) replaceCircleMembersOnRelays(circleId)
    }

    /** Tell each relay serving [circleId] its WHOLE member set (creator after a removal), so members
     *  that dropped out are revoked there. iOS `enrollMembers(replace: true)` parity. */
    private fun replaceCircleMembersOnRelays(circleId: String) {
        val myAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase() ?: return
        val relays = relaysFor(circleId).filter { !it.startsWith("s3:") && it.length == 64 }
        if (relays.isEmpty()) return
        val members = LinkedHashSet<String>()
        members.add(myAcct)
        runCatching { node?.nodeIdHex() }.getOrNull()?.lowercase()?.let { members.add(it) }
        for (t in dialTargets(circleId)) members.add(t.lowercase())
        for (m in runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())) members.add(m.lowercase())
        val list = members.toList()
        scope.launch {
            for (hex in relays) {
                val client = relayClientFor(hex) ?: continue
                val ok = runCatching { client.enrollMembersReplace(circleId, list) }.getOrDefault(false)
                if (ok) Log.i(TAG, "replaced ${list.size} members of $circleId at ${hex.take(8)}")
            }
        }
    }

    /** True if [hex] was explicitly removed from [circleId] (severance) — don't dial / show them there. */
    fun isRemovedFromCircle(circleId: String, hex: String): Boolean = CircleRemovals.contains(circleId, hex)

    // ---- Multi-device roster (iOS-parity; the signed-credential crypto lives in the shared core) ----

    /** Turn THIS device into the primary (master-key holder) that authorizes/revokes the others. A
     *  seedless device holds no master seed and can never be the primary — no-op there. */
    fun enableDeviceRoster() {
        if (core.seedless) return
        DeviceRosterManager.enable(social, core.seed, core.bundle, nodeIdHex)
    }

    /** Ask the primary (over nearby + iroh) to authorize this device with its own revocable key.
     *  Same-seed devices only: the request is bound to the account seed, so nobody else can make one. */
    fun requestDeviceEnrollment() {
        if (core.seedless) return   // a seedless device links through a ticket (frames 28/29)
        val now = System.currentTimeMillis() / 1000
        legacyAskedAt = now
        val payload = LegacyLink.buildRequest(
            core.seed, now, DeviceKeyStore.deviceBundle(), DeviceKeyStore.deviceName, DeviceKeyStore.deviceNodeHex())
        NearbyTransport.broadcast(Wire.frame(Wire.DEVICE_ENROLL, payload))
        runCatching { sendFrame(Wire.DEVICE_ENROLL, payload, nodeIdHex) }   // also the iroh path to my own devices
    }

    /** Revoke a linked device (primary only) — it can decrypt nothing posted afterward. Rotates the
     *  self-sync key too (inside DeviceRosterManager.revoke, §6) so the revoked device also loses its
     *  read/LWW-write access to our account-state channel; publish the rotated-key grants promptly. */
    fun revokeDevice(nodeHex: String) {
        if (core.seedless) return   // only the seed-holding primary revokes
        // A browser may be registered for Web Push under this account: the worker has to be told, or
        // the browser goes on being rung with the credential it kept.
        val wasWeb = DeviceRosterManager.nameOf(nodeHex)?.let { uniffi.haven_ffi.isWebDeviceName(it) } == true
        val revoked = DeviceRosterManager.revoke(nodeHex, social, core.seed)
        if (revoked && wasWeb) revokeWebPush(nodeHex)
        // Tell the removed device, once, with the roster that no longer lists it. Every relay
        // refuses it from here on, so this direct send is the only way it finds out; without it a
        // removed browser sat on what it had for ever. Best effort.
        if (revoked) {
            val rosterWire = runCatching { social.myDeviceRosterWire() }.getOrDefault(ByteArray(0))
            if (rosterWire.isNotEmpty()) sendFrame(Wire.DEVICE_ROSTER, rosterWire, nodeHex)
        }
        scope.launch { runCatching { SelfSyncCoordinator.sync(social) } }   // publish the rotated-key grants
    }

    /** Step this device down from being the primary (e.g. the wrong device claimed the role). */
    fun stepDownAsPrimary() {
        DeviceRosterManager.stepDown()
    }

    // ---- Legacy same-seed link (frames 24 / 25) --------------------------------------------------
    //   A seed-holding device acts on a frame-24 request only while the person has the "link a device"
    //   session open, only if the request carries a fresh MAC under this account's seed, and only after
    //   the person confirms that device on this screen. Nothing is issued or added to the roster before.

    /** When this device last asked to be linked (unix seconds, 0 = never): a grant is stored only then. */
    @Volatile private var legacyAskedAt = 0L
    /** The link session accepts requests until this unix second (0 = closed). */
    @Volatile private var legacyOpenUntil = 0L

    class LegacyLinkRequest(val deviceHex: String, val name: String, val bundle: ByteArray)
    /** Requests waiting for the person's confirmation (empty unless a session is open). */
    val legacyLinkPending = mutableStateOf<List<LegacyLinkRequest>>(emptyList())
    /** True while the link session is open. */
    val legacyLinkOpen = mutableStateOf(false)

    /** The person opened "link a device": accept seed-bound requests for the next ten minutes. */
    fun legacyLinkStart(): Boolean {
        if (core.seedless) return false
        legacyOpenUntil = System.currentTimeMillis() / 1000 + LegacyLink.TTL_SECS
        scope.launch(Dispatchers.Main) { legacyLinkPending.value = emptyList(); legacyLinkOpen.value = true }
        return true
    }

    fun legacyLinkClose() {
        legacyOpenUntil = 0L
        scope.launch(Dispatchers.Main) { legacyLinkPending.value = emptyList(); legacyLinkOpen.value = false }
    }

    /** Close the session once its time is up (called by the screen while it shows the session). */
    fun legacyLinkExpireIfDue() {
        if (legacyOpenUntil != 0L && System.currentTimeMillis() / 1000 >= legacyOpenUntil) legacyLinkClose()
    }

    /** The person confirmed this device: issue its credential, add it to the signed roster, send the grant. */
    fun legacyLinkApprove(deviceHex: String): Boolean {
        if (core.seedless) return false
        if (System.currentTimeMillis() / 1000 >= legacyOpenUntil) return false
        val req = legacyLinkPending.value.firstOrNull { it.deviceHex.equals(deviceHex, ignoreCase = true) } ?: return false
        scope.launch(Dispatchers.Main) { legacyLinkPending.value = legacyLinkPending.value.filter { it !== req } }
        DeviceRosterManager.enable(social, core.seed, core.bundle, nodeIdHex)
        val cred = DeviceRosterManager.addLinkedDevice(req.bundle, req.deviceHex, req.name, social, core.seed) ?: return false
        val out = ArrayList<Byte>()
        Wire.lpAppend(out, req.deviceHex.toByteArray(Charsets.UTF_8))
        Wire.lpAppend(out, cred)
        val grant = out.toByteArray()
        NearbyTransport.broadcast(Wire.frame(Wire.DEVICE_GRANT, grant))
        runCatching { sendFrame(Wire.DEVICE_GRANT, grant, nodeIdHex) }
        scope.launch { runCatching { SelfSyncCoordinator.sync(social) } }   // push my profile + posts
        return true
    }

    fun legacyLinkReject(deviceHex: String) {
        scope.launch(Dispatchers.Main) {
            legacyLinkPending.value = legacyLinkPending.value.filter { !it.deviceHex.equals(deviceHex, ignoreCase = true) }
        }
    }

    /** A legacy (type 24) request arrived. It is only QUEUED, and only inside an open session. */
    private fun handleEnrollmentRequest(payload: ByteArray) {
        if (core.seedless) return   // only a seed-holding primary answers enrollment (legacy 24/25 path)
        val now = System.currentTimeMillis() / 1000
        if (legacyOpenUntil == 0L || now >= legacyOpenUntil) return   // no link session open
        val req = LegacyLink.verify(payload, core.seed, now, DeviceKeyStore.deviceNodeHex(), ::nodeHex) ?: return
        scope.launch(Dispatchers.Main) {
            val cur = legacyLinkPending.value
            if (cur.none { it.deviceHex == req.deviceHex } && cur.size < LegacyLink.MAX_PENDING) {
                legacyLinkPending.value = cur + LegacyLinkRequest(req.deviceHex, req.name, req.bundle)
            }
        }
    }

    /** I'm the requesting device → store the credential the primary issued for my key, but only one I
     *  asked for and only if my account really signed it for my key. */
    private fun handleDeviceGrant(payload: ByteArray) {
        val r = Wire.Reader(payload)
        val hex = r.lp()?.toString(Charsets.UTF_8) ?: return
        val cred = r.lp() ?: return
        if (!LegacyLink.grantWasAskedFor(legacyAskedAt, System.currentTimeMillis() / 1000)) return   // I did not ask
        if (hex != DeviceKeyStore.deviceNodeHex()) return   // not for me
        val signedFor = runCatching { uniffi.haven_ffi.verifyDeviceCredential(core.bundle, cred) }.getOrNull() ?: return
        if (!signedFor.equals(hex, ignoreCase = true)) return   // not signed by my account for my key
        DeviceCredentialStore.save(cred)
        legacyAskedAt = 0L
        scope.launch(Dispatchers.Main) { feedVersion.value++ }
    }

    // ---- Seedless enrollment (seed-drop S4, plan §3/§4) ----------------------------------------
    //   New devices get a device key + credential + granted self-sync key and NEVER the seed. The
    //   request is self-authenticating (MAC under the ticket secret) and the grant carries everything
    //   a seedless device needs. Frames 28/29 sit alongside the legacy seeded 24/25 path, which stays
    //   working for old links during the transition.

    /** Single-use enrollment tickets this primary is currently offering, keyed by secret hex. */
    private val pendingTickets = SharedCollections.map<uniffi.haven_ffi.EnrollTicketFfi>()
    /** The grant last issued, repeatable to the device it was issued for ([IssuedEnrollGrant]). */
    @Volatile private var issuedEnrollGrant: IssuedEnrollGrant? = null
    /** The ticket secret hex the pending (confirm-gated) request matched. */
    private var pendingRequestSecret: String? = null
    /** The ticket the new device is currently linking against (null = not linking). */
    private var pendingLinkTicket: uniffi.haven_ffi.EnrollTicketFfi? = null
    private val TICKET_TTL_SECS: ULong = 600u   // 10-minute single-use window (plan §3.2)

    /** A frame-28 request the primary must confirm before granting (plan §4.2). */
    data class SeedlessEnrollPrompt(val deviceHex: String, val name: String, val deviceBundle: ByteArray)

    /** PRIMARY: the `haven-enroll:` QR text currently offered ("" = none). */
    val seedlessTicketUri = mutableStateOf("")
    /** PRIMARY: a pending enroll request awaiting the user's confirm (null = none). */
    val seedlessPendingRequest = mutableStateOf<SeedlessEnrollPrompt?>(null)
    /** NEW DEVICE: request sent, awaiting the grant. */
    val seedlessLinking = mutableStateOf(false)
    /** NEW DEVICE: last linking error to surface (null = none). */
    val seedlessLinkError = mutableStateOf<String?>(null)

    /**
     * PRIMARY: mint a fresh single-use enrollment ticket and return its `haven-enroll:` QR text. Only a
     * seed-holding device that is (or becomes) the primary can authorize — a seedless device returns
     * null. Registers this device as the primary (device #0 = the account key) if it isn't already.
     */
    fun enrollMintTicket(): String? {
        if (core.seedless) return null
        DeviceRosterManager.enable(social, core.seed, core.bundle, nodeIdHex)
        val primaryDevice = hexToBytes32(runCatching { social.myDeviceNodeHex() }.getOrDefault("")) ?: return null
        val relays = allRelays().filter { !it.startsWith("s3:") }.take(4)
        val now = System.currentTimeMillis() / 1000
        val ticket = runCatching {
            uniffi.haven_ffi.enrollIssueTicket(core.bundle, primaryDevice, now.toULong(), relays)
        }.getOrNull() ?: return null
        pendingTickets[bytesToHex(ticket.secret)] = ticket
        val uri = runCatching { uniffi.haven_ffi.enrollTicketEncode(ticket) }.getOrNull() ?: return null
        scope.launch(Dispatchers.Main) { seedlessTicketUri.value = uri }
        return uri
    }

    /**
     * PRIMARY, scan-to-link: tickets minted for a `haven-pair:` code another device SHOWED, by ticket
     * secret → that code. A request under such a ticket is honoured only from the device the code
     * names — reading a code off a screen must not be enough to get a device of one's own onto the
     * account. A ticket this device showed has no entry (whoever holds it may ask, as before).
     */
    private val ticketBoundCode = java.util.concurrent.ConcurrentHashMap<String, String>()

    /** What happened to a `haven-pair:` code this device was asked to answer. */
    enum class PairAnswer { SENT, NOT_A_CODE, EXPIRED, NOT_PRIMARY, UNREACHABLE }

    /**
     * PRIMARY, scan-to-link: another device (a browser on a borrowed computer, say) is SHOWING a
     * `haven-pair:` code because it cannot scan one. Mint a ticket bound to the device that code
     * names and send it there (frame 38), sealed under the code's secret, through the relay the code
     * names. The device then asks to join in the ordinary way and the confirm dialog still decides.
     * Same rules as the desktop's `link_scanned_device` and iOS `answerPairCode`.
     */
    suspend fun answerPairCode(text: String): PairAnswer {
        val code = text.trim()
        val now = (System.currentTimeMillis() / 1000).toULong()
        val parsed = runCatching { uniffi.haven_ffi.pairCodeParse(code) }.getOrNull() ?: return PairAnswer.NOT_A_CODE
        if (runCatching { uniffi.haven_ffi.pairCodeIsExpired(code, now, TICKET_TTL_SECS) }.getOrDefault(true)) {
            return PairAnswer.EXPIRED
        }
        val relay = parsed.relay.trim()
        if (!(relay.startsWith("https://") || relay.startsWith("http://"))) return PairAnswer.NOT_A_CODE
        val deviceHex = bytesToHex(parsed.deviceId)
        val myDevice = runCatching { social.myDeviceNodeHex() }.getOrDefault("")
        if (deviceHex.equals(myDevice, ignoreCase = true)) return PairAnswer.NOT_A_CODE
        if (core.seedless) return PairAnswer.NOT_PRIMARY
        val n = node ?: return PairAnswer.UNREACHABLE
        DeviceRosterManager.enable(social, core.seed, core.bundle, nodeIdHex)
        val primaryDevice = hexToBytes32(myDevice) ?: return PairAnswer.NOT_PRIMARY
        val relays = allRelays().filter { !it.startsWith("s3:") }.take(4)
        val ticket = runCatching {
            uniffi.haven_ffi.enrollIssueTicket(core.bundle, primaryDevice, now, relays)
        }.getOrNull() ?: return PairAnswer.NOT_PRIMARY
        val ticketText = runCatching { uniffi.haven_ffi.enrollTicketEncode(ticket) }.getOrNull()
            ?: return PairAnswer.NOT_PRIMARY
        val offer = runCatching { uniffi.haven_ffi.pairOfferBuild(code, ticketText, now) }.getOrNull()
            ?: return PairAnswer.NOT_A_CODE
        val secretHex = bytesToHex(ticket.secret)
        ticketBoundCode[secretHex] = code
        pendingTickets[secretHex] = ticket
        val frame = Wire.frame(Wire.PAIR_OFFER, offer)
        // The other device is waiting on that relay right now; a dial can still lose a race with its
        // relay registration, so try a few times before saying it did not work.
        for (attempt in 0 until 4) {
            if (runCatching { n.sendToNodeVia(deviceHex, relay, frame) }.isSuccess) return PairAnswer.SENT
            kotlinx.coroutines.delay(700L * (attempt + 1))
        }
        // Nobody was sent this ticket: do not leave it live.
        pendingTickets.remove(secretHex)
        ticketBoundCode.remove(secretHex)
        return PairAnswer.UNREACHABLE
    }

    /** PRIMARY: cancel the pending ticket (closing the QR sheet without a link). */
    fun cancelSeedlessTicket() {
        pendingRequestSecret?.let { pendingTickets.remove(it) }
        pendingTickets.clear()
        ticketBoundCode.clear()
        pendingRequestSecret = null
        scope.launch(Dispatchers.Main) { seedlessTicketUri.value = ""; seedlessPendingRequest.value = null }
    }

    /** PRIMARY: a frame-28 request arrived — verify its MAC against each live ticket, and on a match
     *  surface a confirm sheet (only an explicit confirm issues the grant). */
    // ── Key hand-off between my own devices (frames 39 / 40; core `key_handoff`) ───────────────
    // Every author seals to the devices they know of. A device linked today is known to nobody but
    // its own account, so it showed its own posts and nothing of anyone else's until each contact's
    // app came online and re-sealed for it. The devices already on the account hold the keys, so
    // they hand them over: sealed to the asking device, signed by this one. The core refuses any
    // device that is not an authorized device of my own account, in both directions.

    /** When each of my devices was last answered (device hex → ms). */
    private val keyHandoffAnswered = SharedCollections.map<Long>()

    private fun handleKeyHandoffRequest(senderDevice: String?) {
        val dev = senderDevice?.lowercase()?.takeIf { it.length == 64 } ?: return
        val now = System.currentTimeMillis()
        if ((keyHandoffAnswered[dev] ?: 0L) + 30_000L > now) return
        keyHandoffAnswered[dev] = now
        sendKeyHandoff(dev)
    }

    /** Seal what this device holds to one device of my account and send it. Sends nothing when
     *  the core does not recognise that device as mine. */
    private fun sendKeyHandoff(deviceHex: String) {
        val blob = runCatching { social.exportKeyHandoff(deviceHex) }.getOrDefault(ByteArray(0))
        if (blob.isNotEmpty()) sendFrame(Wire.KEY_HANDOFF, blob, deviceHex)
    }

    /** Keys from another device of my account (the core checks who sealed them). */
    private fun handleKeyHandoff(body: ByteArray) {
        val gained = runCatching { social.importKeyHandoff(body) }.getOrDefault(emptyList())
        if (gained.isEmpty()) return
        Log.i(TAG, "key hand-off: ${gained.size} circle(s) gained keys")
        persist()
        scope.launch { runCatching { pollMailboxOnce() } }
    }

    private fun handleSeedlessEnrollRequest(body: ByteArray) {
        if (core.seedless) return   // only a seed-holding primary authorizes
        val now = (System.currentTimeMillis() / 1000).toULong()
        // The device already approved is asking again: its grant never reached it. Send the same
        // grant to the same device. No prompt, nothing new signed, and nobody else gets anything.
        issuedEnrollGrant?.let { issued ->
            val again = issued.repeatFor(body, now.toLong()) { secret, wire, at ->
                runCatching { uniffi.haven_ffi.enrollVerifyRequest(secret, wire, at.toULong(), TICKET_TTL_SECS) }
                    .getOrNull()?.let { nodeHex(it.deviceBundle) }
            }
            if (again != null) {
                Log.i(TAG, "enroll: the approved device asked again — its grant is sent again")
                NearbyTransport.broadcast(Wire.frame(Wire.SEEDLESS_ENROLL_GRANT, again))
                scope.launch {
                    runCatching { sendFrame(Wire.SEEDLESS_ENROLL_GRANT, again, issued.deviceHex) }
                    runCatching { teachMyDevicesRelayInterfaces(only = issued.deviceHex) }
                }
                return
            }
        }
        for ((secretHex, ticket) in pendingTickets.toMap()) {
            if (runCatching { uniffi.haven_ffi.enrollTicketIsExpired(ticket, now, TICKET_TTL_SECS) }.getOrDefault(true)) {
                pendingTickets.remove(secretHex); ticketBoundCode.remove(secretHex); continue
            }
            val req = runCatching {
                uniffi.haven_ffi.enrollVerifyRequest(ticket.secret, body, now, TICKET_TTL_SECS)
            }.getOrNull() ?: continue
            // A ticket minted for a scanned code enrolls the device that code names and no other.
            val bound = ticketBoundCode[secretHex]
            if (bound != null &&
                !runCatching { uniffi.haven_ffi.pairCodeMatches(bound, req.deviceBundle) }.getOrDefault(false)) {
                continue
            }
            pendingRequestSecret = secretHex
            val deviceHex = nodeHex(req.deviceBundle)
            // The name is what the ACCOUNT signs into the device's credential, and a web device's
            // carries the web mark there (per-circle consent, core `webpolicy`). A device that linked
            // by SHOWING a code is marked here whatever it called itself; the prompt shows it too.
            val name = if (bound != null) uniffi.haven_ffi.webDeviceName(req.name) else req.name
            scope.launch(Dispatchers.Main) {
                seedlessPendingRequest.value = SeedlessEnrollPrompt(deviceHex, name, req.deviceBundle)
            }
            return
        }
    }

    /** PRIMARY: the user confirmed the prompt → issue the credential, union the device into the signed
     *  roster, seal the self-sync-key grant, send frame-29 (nearby + directed), consume the ticket, and
     *  push full state so the new device backfills. */
    fun confirmSeedlessEnroll() {
        if (core.seedless) return
        val prompt = seedlessPendingRequest.value ?: return
        val secretHex = pendingRequestSecret ?: return
        val ticket = pendingTickets[secretHex] ?: return
        scope.launch(Dispatchers.Main) { seedlessPendingRequest.value = null }
        scope.launch {
            // Union the device into MY signed roster (re-signs the DeviceList incl. this device, so the
            // grant's is_authorized(device) check passes) BEFORE reading the wire we ship in the grant.
            DeviceRosterManager.enable(social, core.seed, core.bundle, nodeIdHex)
            DeviceRosterManager.addLinkedDevice(prompt.deviceBundle, prompt.deviceHex, prompt.name, social, core.seed)
                ?: return@launch
            val rosterWire = runCatching { social.myDeviceRosterWire() }.getOrDefault(ByteArray(0))
            if (rosterWire.isEmpty()) return@launch
            val now = (System.currentTimeMillis() / 1000).toULong()
            val relays = allRelays().filter { !it.startsWith("s3:") }.take(4)
            val grant = runCatching {
                uniffi.haven_ffi.enrollAssembleGrant(core.seed, ticket.secret, prompt.deviceBundle,
                    prompt.name, now, rosterWire, relays)
            }.getOrNull() ?: return@launch
            // Sent once, over whatever path exists right now. Keep it: a grant that is lost on the
            // way must be repeatable, or the new device asks for ever (a used ticket answers nothing).
            issuedEnrollGrant = IssuedEnrollGrant(ticket.secret, prompt.deviceHex, grant, ticket.issuedAt.toLong())
            NearbyTransport.broadcast(Wire.frame(Wire.SEEDLESS_ENROLL_GRANT, grant))
            runCatching { sendFrame(Wire.SEEDLESS_ENROLL_GRANT, grant, prompt.deviceHex) }
            // …and the content keys this device holds, so the new device reads what other people
            // posted without waiting for each of them to come online and re-seal for it.
            sendKeyHandoff(prompt.deviceHex)
            // …and how to reach our relays, which a browser device cannot learn any other way.
            runCatching { teachMyDevicesRelayInterfaces(only = prompt.deviceHex) }
            pendingTickets.remove(secretHex)
            pendingRequestSecret = null
            scope.launch(Dispatchers.Main) { seedlessTicketUri.value = "" }
            runCatching { SelfSyncCoordinator.sync(social) }   // push my profile + posts to the new device
        }
    }

    /** PRIMARY: dismiss the confirm prompt without granting. */
    fun dismissSeedlessEnroll() {
        pendingRequestSecret = null
        scope.launch(Dispatchers.Main) { seedlessPendingRequest.value = null }
    }

    /**
     * NEW DEVICE: parse a scanned/pasted `haven-enroll:` ticket and send frame-28 to the primary over
     * both rails (nearby broadcast + directed iroh to the primary's device id), then enter linking mode.
     * Idempotent / re-scannable. Returns false if the text isn't a valid ticket.
     */
    fun beginSeedlessLink(text: String): Boolean {
        val ticket = runCatching { uniffi.haven_ffi.enrollTicketParse(text.trim()) }.getOrNull() ?: return false
        pendingLinkTicket = ticket
        scope.launch(Dispatchers.Main) { seedlessLinkError.value = null; seedlessLinking.value = true }
        if (!sendSeedlessLinkRequest(ticket)) {
            scope.launch(Dispatchers.Main) { seedlessLinking.value = false; seedlessLinkError.value = "Couldn't build the link request." }
            return false
        }
        // One send is not enough: the request (or the grant that answers it) can be lost, and this
        // device then waited on "Linking…" until the person scanned again. Keep asking, as the
        // desktop engine and iOS do, for as long as the ticket could still be honoured. The primary
        // ignores a repeat while its prompt is up and repeats its grant once it has approved.
        scope.launch {
            for (wait in LinkRequestRetry.waitsMs(ticket.issuedAt.toLong(), System.currentTimeMillis() / 1000)) {
                kotlinx.coroutines.delay(wait)
                if (pendingLinkTicket !== ticket) return@launch   // linked, cancelled, or a new ticket
                sendSeedlessLinkRequest(ticket)
            }
        }
        return true
    }

    /** NEW DEVICE: send (or re-send) the frame-28 request for [ticket] on both rails. A fresh
     *  timestamp each time, so a repeat is never refused as stale. False if it could not be built. */
    private fun sendSeedlessLinkRequest(ticket: uniffi.haven_ffi.EnrollTicketFfi): Boolean {
        val now = (System.currentTimeMillis() / 1000).toULong()
        val req = runCatching {
            uniffi.haven_ffi.enrollBuildRequest(ticket.secret, DeviceKeyStore.deviceBundle(),
                DeviceKeyStore.deviceName, now)
        }.getOrNull() ?: return false
        NearbyTransport.broadcast(Wire.frame(Wire.SEEDLESS_ENROLL_REQ, req))
        val primaryHex = bytesToHex(ticket.primaryDevice)
        scope.launch { runCatching { sendFrame(Wire.SEEDLESS_ENROLL_REQ, req, primaryHex) } }
        return true
    }

    /** NEW DEVICE: cancel an in-progress seedless link (back out of the waiting screen). */
    fun cancelSeedlessLink() {
        pendingLinkTicket = null
        scope.launch(Dispatchers.Main) { seedlessLinking.value = false }
    }

    /**
     * NEW DEVICE: accept a frame-29 grant. `enrollOpenGrant` runs ALL FOUR acceptance checks (MAC +
     * account bundle vs ticket, credential names this device, roster authorizes it, self-sync grant
     * opens with our device key); any failure leaves us in linking mode (idempotent, re-scannable) —
     * never a half-identity. On success we persist the grant, discard the throwaway account seed, reset
     * the self-sync base (absence-as-deletion guard — the primary's pushed slot seeds it BEFORE any
     * local diff), and restart into seedless mode.
     */
    private fun handleSeedlessEnrollGrant(body: ByteArray) {
        val ticket = pendingLinkTicket ?: return   // not currently linking (a grant meant for a sibling)
        val grant = runCatching {
            uniffi.haven_ffi.enrollOpenGrant(DeviceKeyStore.deviceAccount().secretSeed(), ticket, body)
        }.getOrNull() ?: return
        val accountNodeHex = bytesToHex(ticket.accountId)
        val accountVerifyHex = bytesToHex(ticket.verification)
        // installSeedless writes the grant + resets the self-sync base (SelfSyncCoordinator
        // beginSeedlessEnrollment) so the first sync ADDS the primary's slot rather than tombstoning.
        HavenCore.installSeedless(appContext, grant, accountNodeHex, accountVerifyHex)
        ProfileStore.get(appContext).markOnboarded()
        pendingLinkTicket = null
        scope.launch(Dispatchers.Main) {
            seedlessLinking.value = false
            restartApp(appContext)   // re-enter init() in seedless mode
        }
    }

    /** True on a seedless device (no account master seed) — surfaces to the UI + self-sync. */
    val isSeedless: Boolean get() = core.seedless
    /** The granted 32-byte self-sync key (seedless only; null on a seeded/legacy device). */
    val selfSyncKey: ByteArray? get() = if (core.seedless) SeedlessStore.selfSyncKey() else null

    /** The members of a circle, with resolved display names — for the roster/management UI. */
    fun membersOf(circleId: String): List<Contact> =
        runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())
            .map { hex -> contacts.firstOrNull { it.idHex == hex } ?: Contact(hex, displayName(hex), "") }

    /** Node ids to DIAL to reach a circle's members: each member's ACCOUNT id (the user-facing contact
     *  handle; still reaches a peer on the pre-device-seed build where account id == node id) PLUS their
     *  DEVICE node ids from the signed roster — the actual reachable transport id, since under device-seed a
     *  friend's account id no longer resolves to any node. Deduped, self-excluded. Parity with iOS dialTargets. */
    private fun dialTargets(circleId: String): List<String> {
        val mineAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase()
        val mineDev = runCatching { social.myDeviceNodeHex() }.getOrNull()?.lowercase()
        val out = LinkedHashSet<String>()
        fun add(h: String) { val l = h.lowercase(); if (l != mineAcct && l != mineDev) out.add(h) }
        val undialable = ArrayList<String>()
        for (a in runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())) {
            add(a)
            val devices = runCatching { social.deviceNodeIdsFor(a) }.getOrDefault(emptyList())
            for (d in devices) add(d)
            val hints = deviceHintsFor(a)
            for (h in hints) add(h)   // invite-link hints (until their roster lands)
            // Nothing but the account id, which is an identity and not an address: this member is
            // unreachable except through a shared relay. Ask the public directory for their devices.
            if (hints.isEmpty() && devices.all { it.lowercase() == a.lowercase() }) undialable.add(a)
        }
        if (undialable.isNotEmpty()) resolveMissingDeviceIds(undialable)
        return out.toList()
    }

    /** My OWN other devices' transport ids — the live-delivery fan-out set (D16 Phase 4b).
     *  Excludes this device (dialing our own id loops iroh's path discovery unboundedly — the
     *  self-connect leak) and the account id (a contact handle that resolves to NO endpoint under
     *  per-device transport seeds, so dialing it is a guaranteed timeout, not a sibling).
     *  Parity with iOS myOtherDeviceTargets. */
    /** My OWN other devices' node ids — who to tell when a ringing call has been handled here.
     *  Empty until their roster is known, which is the honest answer: with no roster there is no way
     *  to address them. iOS FeedStore.myOtherDeviceHexes parity. */
    fun myOtherDeviceHexes(): List<String> = myOtherDeviceTargets()

    private fun myOtherDeviceTargets(): List<String> {
        val mineAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase() ?: return emptyList()
        val mineDev = runCatching { social.myDeviceNodeHex() }.getOrNull()?.lowercase()
        val out = LinkedHashSet<String>()
        for (d in runCatching { social.deviceNodeIdsFor(mineAcct) }.getOrDefault(emptyList())) {
            val l = d.lowercase()
            if (l.length == 64 && l != mineAcct && l != mineDev) out.add(l)
        }
        // Invite/device hints for MY account until self-sync merges the signed own-roster.
        for (h in deviceHintsFor(mineAcct)) {
            val l = h.lowercase()
            if (l.length == 64 && l != mineAcct && l != mineDev) out.add(l)
        }
        return out.toList()
    }

    /** Push a frame straight to my own other devices while they're online (see `haven_net::livedelivery`).
     *  Best-effort by contract: a sibling that's asleep is the EXPECTED case, not an error — the caller's
     *  durable mailbox path always runs regardless of what happens here. */
    private fun liveDeliverToMyDevices(type: Int, payload: ByteArray) {
        for (t in myOtherDeviceTargets()) sendFrame(type, payload, t)
    }

    /** Batched [liveDeliverToMyDevices] — ONE coroutine for MANY frames rather than one per frame.
     *  The catch-up sweep hands over dozens of envelopes at once, and [sendFrame] launches a
     *  coroutine per call: spawning one each would be a needless pile of concurrent dials at the
     *  same few devices, which is precisely the shape that drives iroh path-discovery churn. Sends
     *  sequentially inside a single coroutine instead. Best-effort by contract — a sleeping sibling
     *  is the EXPECTED case, and the durable mailbox path is unaffected. */
    private fun liveDeliverManyToMyDevices(type: Int, payloads: List<ByteArray>) {
        val targets = myOtherDeviceTargets()
        if (targets.isEmpty() || payloads.isEmpty()) return
        val n = node ?: return
        val frames = payloads.map { Wire.frame(type, it) }
        scope.launch {
            for (t in targets) for (f in frames) runCatching { n.sendToNode(t, f) }
        }
    }

    fun unblock(idHex: String) {
        blocked.removeAll { it == idHex }
        saveBlocked()
    }

    private fun acceptContact(
        circleId: String, bundle: ByteArray, idHex: String, name: String, verifyHex: String, helloBack: Boolean,
    ) {
        runCatching { social.addContactBundle(circleId, bundle) }
        ContactRemovals.markReadded(idHex)   // a deliberate (re-)add lifts any contact tombstone (LWW)
        // App-layer activity row: a new connection has no engine event to reduce.
        if (contacts.none { it.idHex == idHex }) ActivityStore.noteConnection(idHex, name)
        scope.launch(Dispatchers.Main) {
            // Upsert: refresh the name/verify on re-add (a removed-then-readded contact must stop
            // resolving to "Someone" — iOS does the same via syncUpsert).
            val i = contacts.indexOfFirst { it.idHex == idHex }
            if (i >= 0) contacts[i] = Contact(idHex, name, verifyHex) else contacts.add(Contact(idHex, name, verifyHex))
            saveContacts()
        }
        persist()
        if (helloBack) {
            sendHello(circleId, idHex)
            // I'm the accepter sharing history → make sure the relay holds it ASAP so the new member
            // can pull from the relay if the direct back-fill doesn't reach them.
            scope.launch { backfillHistoryToRelay(circleId) }
        }
    }

    /** Send our Hello + (optionally) back-fill this circle's events to one node. */
    /** [resendHistory] gates the full per-contact history re-blast. When false we send only the cheap
     *  Hello + relay announce (keeps connections warm) — the history is throttled (see [syncWithContacts]). */
    private fun sendHello(circleId: String, toNodeHex: String, resendHistory: Boolean = true) {
        val hello = helloPayload(circleId) ?: return
        sendFrame(Wire.HELLO, hello, toNodeHex)
        // Store-and-forward the same hello through the circle mailbox (iOS putHello parity): the
        // direct frame reaches nobody when iroh can't dial the peer — cross-NAT is exactly where a
        // circle invite used to die. Addressed to the member's ACCOUNT hex, the one slot every one
        // of their devices claims at the mailbox; a transport/device id goes stale with a re-minted
        // bundle and parks the invite on a slot nobody polls.
        val acct = runCatching { social.accountForDevice(toNodeHex) }.getOrNull() ?: toNodeHex
        scope.launch { runCatching { putHelloMailbox(circleId, acct, hello) } }
        if (resendHistory) {
            // A PAGE, not the whole history — parity with iOS "Lazy history (wire 34)".
            //
            // This used to re-seal and ship EVERY event authored to the circle: real cryptography
            // per event on the sender, an unseal per event on the receiver, and the media backlog
            // dragged along behind it. On an account carrying an imported archive that is hundreds
            // of envelopes before the peer has looked at anything. They get the newest page now and
            // ask for older ones (Wire.HISTORY_REQ) as they scroll, the way media is already fetched
            // only when a tile appears. DMs are read from the beginning, so they keep the full send.
            val envs = runCatching {
                if (circleId.startsWith("dm:")) social.syncEnvelopes(circleId)
                else social.syncEnvelopesPage(circleId, 0uL, HISTORY_PAGE_SIZE)
            }.getOrDefault(emptyList())
            durableKeyState()
            for (env in envs) sendFrame(Wire.EVENT, Wire.eventPayload(circleId, env), toNodeHex)
        }
        // Tell this peer about the circle relays WE have proof of life for (a successful op within
        // 5 min) — plus the relay this device hosts (announced by reannounceOwnRelay). Announcing
        // every relay ever LEARNED made dead relay ids echo around the mesh forever: each member
        // re-broadcast them and receivers reactivated them. A live relay is re-proven constantly
        // by the mailbox poll, so this gates nothing real.
        val nowMs = System.currentTimeMillis()
        for (nodeHex in relaysFor(circleId)) {
            if (relayHealth[nodeHex]?.provenAlive(nowMs, 300_000) != true) continue
            val sealed = relayAnnounceBlob(circleId, nodeHex)
            if (sealed != null) sendFrame(Wire.RELAY_NODE, Wire.eventPayload(circleId, sealed), toNodeHex)
        }
    }

    /** Periodic/triggered sync: greet every contact so circles form + back-fill.
     *
     *  Re-blasting our ENTIRE history (every post → every contact) on every tick flooded the network
     *  with hundreds of thousands of frames, drowning real delivery (the iOS "nothing communicates"
     *  bug). The Hello goes out every tick (cheap, keeps connections warm + bootstraps); the full
     *  per-contact history re-send is throttled to ~once per 3 min — offline members get history from
     *  the mailbox/relay, and a freshly-added contact is back-filled directly by acceptContact. */
    private var lastHistoryResendMs: Long = 0
    private var lastMediaBackfillMs: Long = 0
    /** Last frame-19 re-announce. Must not ride every sync tick (radio + seal cost → heat). */
    private var lastRelayReannounceMs: Long = 0
    /** Last own-device catch-up sweep. Throttled hard (5 min): it re-seals every envelope it sends,
     *  so it must NOT ride the sync tick. See the sweep in [syncWithContacts] for why it exists. */
    private var lastOwnDeviceCatchupMs: Long = 0
    private var ownDeviceCatchupInFlight = false
    fun syncWithContacts() {
        // haven_no_net: the fan-out is a hybrid-PQ seal per member per circle. Refuse before doing
        // that work for a lane that would drop it.
        if (HavenOffline.enabled) return
        if (!ready) return
        // A hybrid-PQ seal per member per circle: never on main. RootScreen calls this on every
        // ON_RESUME, and the e2e launch sampled main parked in sendHello → sealCircleMedia.
        if (onMainThread()) { scope.launch { syncWithContacts() }; return }
        retryParkedRelayAnnounces()
        val nowMs = System.currentTimeMillis()
        val resendHistory = nowMs - lastHistoryResendMs > 180_000   // ~3 min, not every tick
        val snapshot = dialTargets(DEFAULT_CIRCLE)   // account id (handle) + device ids (actual reach)
        // Proactively announce MY device roster (type 27) so a friend can AUTHORIZE + dial my specific device
        // under the per-device transport — without it a freshly-flipped device stays "forbidden" at friends'
        // relays (the roster rode only rare circle key-commits before). Small, signed, idempotent. iOS parity.
        val rosterWire = runCatching { social.myDeviceRosterWire() }.getOrDefault(ByteArray(0))
        for (idHex in snapshot) {
            sendHello(DEFAULT_CIRCLE, idHex, resendHistory = resendHistory)
            if (rosterWire.isNotEmpty()) sendFrame(Wire.DEVICE_ROSTER, rosterWire, idHex)
        }
        // Re-greet anyone we've asked to connect who hasn't answered yet. They are NOT contacts —
        // Android waits for the hello-back before creating one — so `snapshot` above skips them
        // entirely, which left the initial hello as a single unrepeated shot. Their approval is a
        // human tapping a button minutes later, and on cellular they're behind CGNAT with no
        // inbound reachability and no relay mailbox yet, so that one hole we punched has closed by
        // the time they answer. Re-punching each cycle is what gives their reply a path home.
        if (initiated.isNotEmpty()) {
            val expired = ArrayList<String>()
            for ((hex, _) in initiated) {
                if (nowMs - (initiatedAt[hex] ?: nowMs) > initiatedTtlMs) { expired.add(hex); continue }
                if (contacts.any { it.idHex.equals(hex, ignoreCase = true) }) { expired.add(hex); continue }
                sendHello(DEFAULT_CIRCLE, hex)
                if (rosterWire.isNotEmpty()) sendFrame(Wire.DEVICE_ROSTER, rosterWire, hex)
            }
            for (hex in expired) forgetInitiated(hex)
        }
        // Bootstrap device-id exchange over the RELAY: a friend who flipped to the per-device transport no
        // longer resolves by account id, but their relay node (== their device messaging endpoint, one-endpoint
        // design) does. Push my roster there so they learn + authorize my device id — that's what then lets me
        // read their mailbox (fetch their media). Parity with iOS. Skip s3 pseudo-relays + my own node.
        if (rosterWire.isNotEmpty()) {
            val myNode = runCatching { node?.nodeIdHex() }.getOrNull()
            val relayTargets = LinkedHashSet<String>()
            for (c in runCatching { social.circles() }.getOrDefault(emptyList()))
                for (r in relaysFor(c.id)) if (!r.startsWith("s3:") && r != myNode) relayTargets.add(r)
            for (r in relayTargets) sendFrame(Wire.DEVICE_ROSTER, rosterWire, r)
        }
        // Teach each relay this circle's MEMBERS, not just OUR devices. The roster above says "these
        // are my device ids"; it cannot say "this new person belongs here", so a contact invited
        // after the operator pasted the relay link was refused by that relay permanently — every
        // media fetch, mailbox put and devroster read forbidden, which looks like broken sync rather
        // than a membership gap. `RelayAuth::learn` has always accepted this from a member the relay
        // already serves; the verb simply had no caller on any platform. iOS FeedStore.enrollMembers
        // parity. Refused harmlessly when we are the unauthorized one.
        enrollCircleMembers()
        // PULL the rosters we're MISSING. Announcing ours (frame 27, above) only works when the contact
        // is DIRECTLY reachable; between two CGNAT networks it never lands in either direction, so
        // neither side can resolve the other's devices — and a device-signed call frame, the ACCEPT
        // included, then fails the declared-vs-signer check and is dropped as a forgery. Their roster is
        // already sitting on the relay, so ask for it. Cheap and idempotent: only contacts we currently
        // can't resolve, and the ingest is a no-op once we hold it.
        //
        // STRICTLY BOUNDED, and it must stay that way. A contact whose roster is on NO relay never
        // becomes resolvable, so an unguarded version re-asks them forever: one pass per sync tick,
        // every relay, per contact, with long network timeouts — so passes overlap and pile up
        // without limit. That is a dial storm, and iroh answers a dial storm with unbounded
        // path-discovery churn (the self-connect leak / open_path_on_conn OOM already on record).
        // It took a Mac to 28 GB before it was caught. One pass at a time, a few per pass, long
        // per-contact backoff.
        if (!rosterPullInFlight) {
            // UNRESOLVABLE contacts first — we know nothing but their account id, so nothing works
            // for them at all. But do NOT stop there, which is what this used to do:
            //
            //     .filter { deviceNodeIdsFor(hex).all { it == hex } }   // "know nothing about them"
            //
            // Holding SOME device for a contact was treated as knowing their CURRENT devices, so a
            // roster could never be refreshed — only discovered. A contact who starts a new identity,
            // adds a device, or re-installs then has a device id we will never learn, and anything
            // sealed under it is unopenable forever: `open_circle_media` resolves a device sender
            // through the verified roster and returns None when it can't. Media from that contact
            // fails 100% while their TEXT still arrives (events don't need the device roster) —
            // which reads as "decryption is broken" rather than "our roster is stale".
            //
            // The dial-storm guards that matter are unchanged and must stay: one pass in flight,
            // ROSTER_PULL_PER_PASS per pass, and a 10-minute per-contact backoff. Stale contacts ride
            // the same budget, behind the unresolvable ones.
            val resolvable = { hex: String ->
                runCatching { social.deviceNodeIdsFor(hex) }.getOrDefault(emptyList())
                    .any { !it.equals(hex, ignoreCase = true) }
            }
            // No relay to ask (and no hosted store): skip WITHOUT recording attempts — a pass that
            // asked nobody used to burn each contact's full 10-min backoff (a new friend's relays
            // only arrive with the grant / frame 19).
            val hasCandidates = relayHost != null ||
                allRelays().any { !it.startsWith("s3:") }
            val candidates = if (!hasCandidates) emptyList()
                else contacts.map { it.idHex }.filter { rosterPullDue(it) }
            val due = (candidates.filterNot(resolvable) + candidates.filter(resolvable))
                .take(ROSTER_PULL_PER_PASS)
            if (due.isNotEmpty()) {
                rosterPullInFlight = true
                Log.i(TAG, "devroster: pulling ${due.size} contact roster(s) from relays: ${due.map { it.take(8) }}")
                scope.launch {
                    try {
                        for (hex in due) {
                            noteRosterPullAttempt(hex)
                            runCatching { fetchContactRoster(hex) }
                        }
                    } finally {
                        rosterPullInFlight = false
                    }
                }
            }
        }
        if (resendHistory) lastHistoryResendMs = nowMs
        // Own-device catch-up over the INTERNET. The receive-time fan-out (handleEvent) only helps
        // events arriving from NOW ON — a DM already sitting on one device and missing from another
        // stays missing, because handleEvent never runs for it again. A catch-up covering all authors
        // existed only over the NEARBY transport, gated on a sibling being physically connected, so
        // two devices on different networks never reconciled at all.
        //
        // BOUNDED, deliberately, and it must stay that way:
        //  - only when I actually HAVE other devices (no targets → no work at all),
        //  - at most OWN_DEVICE_CATCHUP_LIMIT events per circle,
        //  - no more often than every 5 minutes — this re-seals per envelope, so it is real CPU and
        //    battery and must not ride the sync tick,
        //  - a single in-flight guard, so slow passes cannot overlap and pile up (the roster-pull
        //    dial-storm shape documented above),
        //  - batched into ONE coroutine per sweep via liveDeliverManyToMyDevices, not one dial per
        //    envelope.
        // Siblings dedupe on receive, so repeating a sweep is harmless.
        if (!ownDeviceCatchupInFlight &&
            nowMs - lastOwnDeviceCatchupMs > 300_000 &&
            myOtherDeviceTargets().isNotEmpty()
        ) {
            lastOwnDeviceCatchupMs = nowMs
            ownDeviceCatchupInFlight = true
            val cids = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
            scope.launch {
                try {
                    for (cid in cids) {
                        // ALL authors — the point is my friends' messages that reached one device only.
                        val envs = runCatching {
                            social.exportRecentEnvelopes(cid, OWN_DEVICE_CATCHUP_LIMIT)
                        }.getOrDefault(emptyList())
                        durableKeyState()
                        if (envs.isNotEmpty()) {
                            liveDeliverManyToMyDevices(Wire.EVENT, envs.map { Wire.eventPayload(cid, it) })
                        }
                    }
                } finally {
                    ownDeviceCatchupInFlight = false
                }
            }
        }
        // Throttle frame-19 re-announce to ~3 min (parity with iOS heat fix). Fresh peers still get
        // it on nearby connect / adopt; this is only the periodic safety net.
        if (nowMs - lastRelayReannounceMs > 180_000) {
            lastRelayReannounceMs = nowMs
            reannounceOwnRelay()
        }
        // Push MY media up to every circle relay periodically (idempotent — skips blobs already present),
        // so a sibling reading the relay finds it. The nearby chunk path is unreliable; the relay is durable.
        // Parked (not skipped for good) during a call / Battery Saver / SEVERE+: the next tick after the
        // gate lifts runs it. Merely warm (MODERATE) keeps backing up — the relay upload is what
        // spares this device every future peer serve (HeavyWorkPolicy).
        if (nowMs - lastMediaBackfillMs > 120_000 && !HeavyWorkMonitor.current.suspendHeavyIO) {
            lastMediaBackfillMs = nowMs
            // Event envelopes at most DAILY (persisted across launches): re-uploads are idempotent
            // now (deterministic envelopes + the persisted seen-set), but the re-seal is still a
            // hybrid signature per event — not something to burn every 2 minutes. Before this
            // gate, every 2-minute tick re-sealed the whole history into fresh envelope bytes →
            // a new mailbox entry per event per tick, the bloat behind the slow cold start.
            // Media stays on the 2-minute cadence (its backup queue skips blobs already present).
            val eventsToo = nowMs - prefs.getLong("lastEventBackfillMs", 0L) > 86_400_000L
            if (eventsToo) prefs.edit().putLong("lastEventBackfillMs", nowMs).apply()
            scope.launch { runCatching { drainOutbox() } }
            scope.launch { runCatching { for (c in social.circles()) backfillMailbox(c.id, eventsToo = eventsToo) } }
            // Re-publish our account-signed device roster to every known relay, so a HEADLESS relay (which
            // only knows account ids from its operator link) authorizes THIS device's id and stops
            // ERR-forbidding our mailbox ops — the "my own NAS relay rejects my phone" fix. iOS
            // SharedStore.publishDeviceRoster parity.
            scope.launch { runCatching { publishDeviceRoster() } }
        }
    }

    /**
     * Publish this device's account-signed device roster to every known relay under
     * `haven/devroster/<accountHex>`. A device connects to a relay AS its DEVICE id, but a HEADLESS relay
     * only knows ACCOUNT ids (from the operator's link), so without this it ERR-forbids every one of the
     * account's devices' mailbox ops. The wire (from [HavenSocial.exportOwnRoster]) carries the account
     * bundle + an account-SIGNED DeviceList, so the relay verifies it WITHOUT decrypting anything and then
     * authorizes the account's device ids (haven-net verify_devroster). The key is permission-free, so
     * this write is allowed BEFORE authorization (the bootstrap). Idempotent + cheap; called on the sync
     * timer so a restarted relay re-learns our devices promptly. iOS SharedStore.publishDeviceRoster parity.
     */
    // Relays that already hold this exact roster, and when we confirmed it. A roster is ~30 KB (each
    // device credential carries a hybrid PQ signature), and this ran on the sync tick against EVERY
    // relay — tens of KB every couple of minutes, per relay, forever, whether or not anything had
    // changed. That is what produced "relay put timed out" / ConnectionLost in the field logs and
    // starved the rest of sync. Content is what matters, so key on the wire's hash: an unchanged
    // roster is re-sent only after ROSTER_REPUBLISH_MS as liveness, and any CHANGE republishes
    // immediately. iOS SharedStore.rosterPublished parity.
    private val rosterPublished = SharedCollections.map<Pair<Int, Long>>()   // node → (wire hash, confirmed at)
    private val rosterRepublishMs = 1_800_000L   // 30 min

    private suspend fun publishDeviceRoster(force: Boolean = false) {
        val r = runCatching { social.exportOwnRoster() }.getOrDefault(emptyList()).firstOrNull() ?: return
        val wire = r.wire
        if (wire.isEmpty()) return
        val key = "haven/devroster/${r.accountHex}"
        val wireHash = wire.contentHashCode()
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        var skipped = 0
        for (nodeHex in allRelays()) {
            if (nodeHex.startsWith("s3:")) continue
            // Our OWN hosted relay: write straight into the local store (no iroh self-dial).
            if (hostedHex != null && nodeHex == hostedHex) { runCatching { relayHost?.localPut(key, wire) }; continue }
            // Already holds these exact bytes and confirmed recently → nothing to say.
            val seen = rosterPublished[nodeHex]
            if (!force && seen != null && seen.first == wireHash &&
                System.currentTimeMillis() - seen.second < rosterRepublishMs) { skipped++; continue }
            // Relay HTTP interface first (the reliable cross-NAT path), else the iroh dial.
            val entry = relayEntries[nodeHex]
            if (entry != null && entry.httpToken.isNotEmpty()) {
                var done = false
                var refused = false
                for (base in httpUrlsFor(entry)) {
                    val r = relayHttpPut(base, entry.httpToken, key, wire)
                    if (r.isSuccess) {
                        markRelaySeen(nodeHex); rosterPublished[nodeHex] = wireHash to System.currentTimeMillis()
                        // A 200 does NOT prove the relay STORED this roster. `verify_devroster_put`
                        // answers an out-of-date version with AuthOnly: it takes our signed device
                        // ids into the auth union, keeps the NEWER blob on disk, and still replies
                        // 200 OK ("the PUT was legitimate; the relay just had a newer blob").
                        //
                        // So the R6 rollback remedy below never fired — it keys off a REFUSAL, and
                        // there isn't one. We recorded success, never adopted the newer roster, and
                        // re-published the same stale bytes on the next pass, forever. That is the
                        // relay's endless "devroster PUT lost version race" line, and the device
                        // stayed unauthorized the whole time.
                        //
                        // Only pay for this when there IS a problem: if the relay is still refusing
                        // us elsewhere, a 200 here is suspect, so pull back what it actually holds.
                        if (refusedStreak.containsKey(nodeHex)) {
                            adoptNewerOwnRosterAndRetry(nodeHex, key, wire, RelayForbidden())
                        }
                        done = true; break
                    }
                    // The devroster key is permission-FREE, so a refusal here is the relay rejecting our
                    // SIGNATURE, not our membership — noteRefused would only schedule a heal that repeats
                    // this very publish. Still never back the URL off: this is the one write that
                    // authorizes all the others, and sealing it for two minutes is how a device stays
                    // unauthorized (and unable to upload) far longer than it needs to.
                    if (r.exceptionOrNull() is RelayForbidden) refused = true else markHttpUrlBad(base)
                }
                if (done) continue
                if (refused) {
                    // The relay REJECTED our signed roster on the reliable rung. On HTTP-only
                    // reachability (emulator NAT, CGNAT both ends) the iroh fallback below dies in
                    // discovery ("dial in cooldown") and never surfaces the refusal — so the R6
                    // rollback remedy must hook HERE too, or a device that fell behind the fleet
                    // roster can never re-authorize (its selfsync + uploads stay 403 forever).
                    adoptNewerOwnRosterAndRetry(nodeHex, key, wire, RelayForbidden())
                    continue
                }
            }
            val client = relayClientFor(nodeHex) ?: continue
            runCatching { client.put(key, wire) }
                .onSuccess {
                    markRelayOk(nodeHex); rosterPublished[nodeHex] = wireHash to System.currentTimeMillis()
                    Log.i(TAG, "devroster put OK relay=${nodeHex.take(8)} — relay should now authorize our device")
                }
                .onFailure {
                    relayFailed(nodeHex)
                    Log.i(TAG, "devroster put FAIL relay=${nodeHex.take(8)}: ${it.message}")
                    adoptNewerOwnRosterAndRetry(nodeHex, key, wire, it)
                }
        }
        if (skipped > 0) Log.i(TAG, "devroster: $skipped relay(s) already hold this exact roster — not re-sending ${wire.size} B each")
    }

    /**
     * Recover from a REFUSED publish of our own roster.
     *
     * `verify_devroster_put` applies a rollback defense: a validly-signed roster whose version is
     * strictly OLDER than the one already stored is refused (audit R6). That is correct against
     * replay, but it deadlocks a device that has simply fallen behind — say another of our devices
     * published a newer version. The publish is the BOOTSTRAP that authorizes this device, so being
     * refused means the device can never become authorized, and every later op (media PUT, media GET,
     * frame-9 call forwarding) is forbidden too — which is why the callee's ACCEPT never arrives and
     * the call never connects. [healForbiddenRelays] cannot help: it answers a refusal by
     * re-publishing, and the publish is what is refused.
     *
     * So adopt what we're being out-versioned by, then publish again at that version. Pulling our own
     * roster back is safe for the same reason the relay's own check is: [fetchContactRoster] ingests
     * through `ingestRosterWire`, which verifies the ACCOUNT signature, and only our account key could
     * have produced it — a relay can serve it, never forge it. iOS
     * SharedStore.adoptNewerOwnRosterAndRetry parity.
     */
    /** Last member-enroll per circle — the member set changes rarely, so once per 10 min is plenty —
     *  and the relays that enroll reached: a relay added since then opens the gate ([RelayIntroduction]). */
    private val lastEnrollMs = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val lastEnrollRelays = java.util.concurrent.ConcurrentHashMap<String, Set<String>>()
    /** The member list a relay last ACCEPTED per circle (set only when an enroll landed) and whether
     *  the latest attempt landed — so a member who joined without an approval re-opens the gate, and a
     *  lost attempt retries in a minute instead of ten. */
    private val lastEnrollMembers = java.util.concurrent.ConcurrentHashMap<String, Set<String>>()
    private val lastEnrollLanded = java.util.concurrent.ConcurrentHashMap<String, Boolean>()

    /** Which relays each circle had at the last [noteRelayJoins] — the diff is what JOINED. Seeded by
     *  [loadRelayNodes] so a relaunch introduces nothing. Guarded by [relayIntro]. */
    private var relayJoinSeen: Map<String, Set<String>> = emptyMap()
    private var relayJoinSeenDefault = ""
    private var relayJoinSeeded = false
    private val relayIntro = RelayIntroduction()

    private fun relayJoinSnapshot(): Map<String, Set<String>> =
        relayNodes.mapValues { (_, v) -> v.map { it.lowercase() }.toSet() }

    /**
     * Every relay mutation ends in [saveRelayNodes], which calls this: diff the per-circle relay lists
     * (and the all-circles default) against the last snapshot, and introduce ourselves to whatever just
     * JOINED a circle — our signed device roster, then the circle's members — a beat later instead of
     * on the next roster tick / 10-minute enroll gate. iOS `FeedStore.relayJoined` parity.
     */
    private fun noteRelayJoins() {
        val now = System.currentTimeMillis()
        val schedule = synchronized(relayIntro) {
            val cur = relayJoinSnapshot()
            val def = defaultRelayHex.lowercase()
            if (!relayJoinSeeded) {
                relayJoinSeen = cur; relayJoinSeenDefault = def; relayJoinSeeded = true
                return
            }
            var sched = false
            for ((cid, relays) in cur) {
                val before = relayJoinSeen[cid] ?: emptySet()
                for (r in relays) if (r !in before) sched = relayIntro.noteJoined(cid, r, now) || sched
            }
            if (def.isNotEmpty() && def != relayJoinSeenDefault)
                sched = relayIntro.noteJoined(RelayIntroduction.ALL_CIRCLES, def, now) || sched
            relayJoinSeen = cur; relayJoinSeenDefault = def
            sched
        }
        if (schedule) scope.launch {
            delay(RelayIntroduction.DEBOUNCE_MS)
            introduceToJoinedRelays()
        }
    }

    private var keylessWatch = KeylessScopeWatch()
    private val keylessRescopePending = java.util.concurrent.atomic.AtomicBoolean(false)
    /** Coalescing window for [noteKeylessScope]; unit tests park it so a re-scope runs only when they call it. */
    @Volatile private var keylessRescopeDelayMs = 500L

    /**
     * Every relay mutation ends in [saveRelayNodes]; a contact change calls [relayScope] invalidate: re-scope
     * the circles that had no relay list of their own ([KeylessScopeWatch]) and backfill whichever gained
     * one, so an event authored before the relay was known is not stranded. Coalesced, off the save lock.
     */
    private fun noteKeylessScope() {
        if (!keylessRescopePending.compareAndSet(false, true)) return
        scope.launch {
            delay(keylessRescopeDelayMs)
            keylessRescopePending.set(false)
            rescopeKeylessCircles()
        }
    }

    private suspend fun rescopeKeylessCircles() {
        val cur = runCatching {
            social.circles().map { it.id }.associateWith { cid ->
                val keyless = !relayNodes.containsKey(cid)
                val relays = (relaysFor(cid) + if (keyless) circleFallbackRelays(cid) else emptyList()).toSet()
                KeylessScopeWatch.Scope(keyless, relays)
            }
        }.getOrNull() ?: return
        val gained = keylessWatch.gained(cur)
        if (gained.isEmpty()) return
        Log.i(TAG, "relay scope: ${gained.size} key-less circle(s) gained a relay — backfilling")
        for (cid in gained) backfillMailbox(cid)
        pollMailbox()
    }

    private suspend fun introduceToJoinedRelays() {
        val ids = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        val cids = synchronized(relayIntro) { relayIntro.drain(ids) }
        if (cids.isEmpty()) return
        Log.i(TAG, "introducing to newly joined relay(s): ${cids.size} circle(s)")
        // Roster FIRST: the enroll is refused unless the relay already serves this device, and a
        // headless relay learns our device ids only from the roster. Unchanged-roster skips keep this
        // to the relays that have never had it.
        runCatching { publishDeviceRoster() }
        runCatching { enrollCircleMembers(only = cids.toSet(), force = true) }
    }

    /**
     * Tell every relay serving a circle who its members are, so a peer the operator never listed in
     * the relay link is still served. Best-effort: a relay that refuses (because WE are the one it
     * doesn't serve) or that predates the verb just keeps its existing set.
     */
    private fun enrollCircleMembers(only: Set<String>? = null, force: Boolean = false) {
        val nowMs = System.currentTimeMillis()
        val myAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase() ?: return
        val myNode = runCatching { node?.nodeIdHex() }.getOrNull()?.lowercase()
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            if (only != null && c.id !in only) continue
            val relays = relaysFor(c.id).filter { !it.startsWith("s3:") && it.length == 64 }
            if (relays.isEmpty()) continue
            // Rule (2) of `learn`: name OURSELVES or the relay declines the whole request.
            val members = LinkedHashSet<String>()
            members.add(myAcct)
            myNode?.let { members.add(it) }
            for (t in dialTargets(c.id)) members.add(t.lowercase())
            if (members.size <= 1) continue
            val memberSet = members.toSet()
            // A relay added since the last enroll has never heard the list: the gate opens for it. So does
            // a member set the relay has not accepted yet, and a failed attempt after a short retry gap.
            if (!RelayIntroduction.enrollDue(nowMs, lastEnrollMs[c.id], lastEnrollRelays[c.id] ?: emptySet(),
                    relays, force, membersChanged = memberSet != lastEnrollMembers[c.id],
                    lastLanded = lastEnrollLanded[c.id] ?: true)) continue
            lastEnrollMs[c.id] = nowMs
            lastEnrollRelays[c.id] = relays.map { it.lowercase() }.toSet()
            val list = members.toList()
            scope.launch {
                var landed = false
                for (hex in relays) {
                    val client = relayClientFor(hex) ?: continue
                    val ok = runCatching { client.enrollMembers(c.id, list) }.getOrDefault(false)
                    if (ok) {
                        landed = true
                        Log.i(TAG, "enrolled ${list.size} members of ${c.id} at ${hex.take(8)}")
                    }
                }
                lastEnrollLanded[c.id] = landed
                if (landed) lastEnrollMembers[c.id] = memberSet
            }
        }
    }

    private suspend fun adoptNewerOwnRosterAndRetry(nodeHex: String, key: String, sent: ByteArray, error: Throwable) {
        // RelayForbidden is the HTTP rung's refusal (its message says "refused", not "forbidden").
        if (error !is RelayForbidden && error.message?.lowercase()?.contains("forbidden") != true) return
        val acct = runCatching { social.exportOwnRoster() }.getOrDefault(emptyList()).firstOrNull()?.accountHex ?: return
        Log.i(TAG, "devroster refused by ${nodeHex.take(8)} — pulling the newer roster it holds and re-publishing")
        if (!fetchContactRoster(acct)) {
            Log.i(TAG, "devroster: could not read our own stored roster back from any relay — still unauthorized on ${nodeHex.take(8)}")
            return
        }
        val fresh = runCatching { social.exportOwnRoster() }.getOrDefault(emptyList()).firstOrNull() ?: return
        if (fresh.wire.contentEquals(sent)) {
            Log.i(TAG, "devroster: adopted roster is identical to the one refused — refusal is NOT a version rollback on ${nodeHex.take(8)}")
            return
        }
        // Re-publish at the adopted version — HTTP rung first (the reliable cross-NAT path, and the
        // only one on an HTTP-only reachability), then the iroh dial (original behavior).
        val entry = relayEntries[nodeHex]
        if (entry != null && entry.httpToken.isNotEmpty()) {
            for (base in httpUrlsFor(entry)) {
                val r = relayHttpPut(base, entry.httpToken, key, fresh.wire)
                if (r.isSuccess) {
                    markRelaySeen(nodeHex); rosterPublished[nodeHex] = fresh.wire.contentHashCode() to System.currentTimeMillis()
                    Log.i(TAG, "devroster http-put OK relay=${nodeHex.take(8)} after adopting its newer roster — this device is authorized again")
                    return
                }
                if (r.exceptionOrNull() !is RelayForbidden) markHttpUrlBad(base)
            }
        }
        val client = relayClientFor(nodeHex) ?: return
        runCatching { client.put(key, fresh.wire) }
            .onSuccess {
                markRelayOk(nodeHex); rosterPublished[nodeHex] = fresh.wire.contentHashCode() to System.currentTimeMillis()
                Log.i(TAG, "devroster put OK relay=${nodeHex.take(8)} after adopting its newer roster — this device is authorized again")
            }
            .onFailure { Log.i(TAG, "devroster STILL refused by ${nodeHex.take(8)} after adopting: ${it.message}") }
    }

    /**
     * PULL a CONTACT's device roster from the relays and ingest it — the missing half of
     * [publishDeviceRoster], which only ever PUSHED our own.
     *
     * The only other way to learn a contact's roster is frame 27, sent over a DIRECT iroh send on the
     * periodic sweep. That never arrives when neither peer is directly reachable — two CGNAT networks,
     * Starlink being the everyday case. Without their roster `accountForDevice` cannot map their
     * signing device to their account, so every device-signed call frame they send us fails the
     * declared-vs-signer check in [CallManager.openCallFrame] and is discarded as a forgery. That is
     * precisely "the callee answers, the caller sits on Calling forever": their ACCEPT arrives and we
     * throw it away. The relay has been holding their roster the whole time — nobody ever asked for it.
     *
     * Safe against a hostile relay: `ingestRosterWire` verifies the ACCOUNT signature over the
     * DeviceList itself and refuses anything that doesn't bind to the account named in the key, so a
     * relay can serve these bytes but cannot forge or alter them. iOS SharedStore.fetchContactRoster
     * parity.
     */
    /** True while a roster-pull pass is running — see the bounding note at the call site. */
    @Volatile private var rosterPullInFlight = false
    /** When each contact's roster was last ASKED for, so an unresolvable contact costs ~nothing. */
    private val rosterPullAt = mutableMapOf<String, Long>()

    /**
     * A roster just landed, so senders we could not resolve a moment ago may be resolvable now.
     *
     * Blobs that failed to open were parked in [unopenableMedia] and deliberately not re-fetched
     * this session — correct when the BYTES are bad, wrong when the bytes were fine and we simply
     * could not resolve who sealed them. Learning a device roster is exactly the event that changes
     * that answer, so clear the parking lot and let the next sweep try again; anything genuinely
     * corrupt just fails once more and parks itself right back.
     */
    /// A roster change moves the circle epoch. Re-seal my own history under the NEW epoch so members
    /// who advanced (or joined) past the old one can still read what I already posted — the full
    /// bundle is the documented mechanism for exactly this, it was simply never triggered here.
    /// Throttled: the re-seal is a hybrid signature per event, so a roster that changes twice in
    /// quick succession must not run it twice.
    private var lastResealAt = 0L
    private fun resealAfterEpochChange(circleIds: List<String>? = null) {
        val now = System.currentTimeMillis()
        synchronized(this) {
            if (now - lastResealAt < RESEAL_MIN_INTERVAL_MS) return
            lastResealAt = now
        }
        scope.launch {
            runCatching {
                // Scoped to the circles whose epoch actually moved. Re-sealing everything was 96s of
                // hybrid-PQ signatures per trigger, nearly all of it for circles that hadn't changed.
                val ids = circleIds ?: social.circles().map { it.id }
                for (cid in ids) backfillMailbox(cid, eventsToo = true)
            }.onFailure { Log.w(TAG, "re-seal after epoch change failed", it) }
        }
    }

    private fun onRosterLearned() {
        val n = unopenableMedia.size
        if (n == 0) return
        // Re-OPEN the bytes we kept rather than clearing the parking lot. Clearing only un-skipped
        // the refs so the next sweep re-downloaded them — which never helped, because the reason
        // they failed was the key, not the bytes.
        Log.i(TAG, "roster learned — re-opening $n quarantined media ref(s)")
        retryParkedOpens()
    }

    private fun rosterPullDue(accountHex: String): Boolean {
        val last = synchronized(rosterPullAt) { rosterPullAt[accountHex.lowercase()] } ?: return true
        return System.currentTimeMillis() - last > ROSTER_PULL_BACKOFF_MS
    }

    /** Forget the pull backoff for one contact (or all, null): a relay was just adopted, a friend
     *  approved, or a grant arrived — new reason to expect the roster is fetchable now. */
    private fun clearRosterPullBackoff(accountHex: String?) {
        synchronized(rosterPullAt) {
            if (accountHex == null) rosterPullAt.clear() else rosterPullAt.remove(accountHex.lowercase())
        }
    }

    private fun noteRosterPullAttempt(accountHex: String) {
        synchronized(rosterPullAt) {
            rosterPullAt[accountHex.lowercase()] = System.currentTimeMillis()
            if (rosterPullAt.size > 500) rosterPullAt.clear()
        }
    }

    suspend fun fetchContactRoster(accountHex: String): Boolean {
        val acct = accountHex.lowercase()
        if (acct.length != 64) return false
        val key = "haven/devroster/$acct"
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        // Our own hosted store first — no dial, and a relay-hosting device usually already holds it.
        if (hostedHex != null) {
            val wire = runCatching { relayHost?.localGet(key) }.getOrNull()
            if (wire != null && wire.isNotEmpty() && runCatching { social.ingestRosterWire(wire) }.getOrDefault(false)) {
                Log.i(TAG, "devroster PULLED ${acct.take(8)} from own store — their devices are now resolvable")
                authorizeMembership()
                onRosterLearned()
                return true
            }
        }
        for (nodeHex in allRelays()) {
            if (nodeHex.startsWith("s3:")) continue
            if (hostedHex != null && nodeHex == hostedHex) continue
            val entry = relayEntries[nodeHex]
            if (entry != null && entry.httpToken.isNotEmpty()) {
                for (base in httpUrlsFor(entry)) {
                    val r = relayHttpGet(base, entry.httpToken, key)
                    // A refusal here routes through noteRefused, so a relay that doesn't know us yet
                    // triggers a roster publish rather than a backoff — the same self-heal as media.
                    if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "devroster read for ${acct.take(8)}"); continue }
                    if (r.isFailure) { markHttpUrlBad(base); continue }
                    val wire = r.getOrNull()
                    // Say WHICH of the two failures happened. "no PULLED line" covered both "the
                    // relay doesn't have it" and "we fetched it and could not ingest it", which need
                    // completely different fixes.
                    if (wire == null || wire.isEmpty()) {
                        Log.i(TAG, "devroster MISS ${acct.take(8)} at ${nodeHex.take(8)} — relay has no roster for them")
                    } else {
                        // -1 refused, 0 already current, 1 stored. Ingest ONCE and branch on the
                        // answer: calling this twice used to do the whole verify + drain twice per
                        // relay, and could not tell "already have it" from "refused" at all.
                        when (runCatching { social.ingestRosterWireStatus(wire) }.getOrDefault((-1).toByte())) {
                            (-1).toByte() -> Log.w(TAG, "devroster REFUSED ${acct.take(8)} from ${nodeHex.take(8)} (${wire.size} B) — forged, or a rollback to an older version")
                            0.toByte() -> {
                                // Known and unchanged. The roster IS learned, so run the recovery —
                                // but keep asking the other relays, because one of them may hold a
                                // NEWER roster and stopping here pins us a version behind forever.
                                markRelaySeen(nodeHex)
                                authorizeMembership()
                                onRosterLearned()
                            }
                            else -> {
                                markRelaySeen(nodeHex)
                                Log.i(TAG, "devroster PULLED ${acct.take(8)} from relay ${nodeHex.take(8)} — roster CHANGED")
                                authorizeMembership()
                                onRosterLearned()
                                // The roster changed — but which circles' epochs MOVED is the
                                // engine's call, not ours. Force-resealing ALL circles here cost
                                // ~100s per trigger on device and was the android echo/full-photo
                                // lag; the epoch_moved flag (drained scoped here and every poll)
                                // repairs exactly the circles that need it.
                                drainEpochMoved()
                                return true
                            }
                        }
                    }
                }
            }
            val client = relayClientFor(nodeHex) ?: continue
            val wire = runCatching { client.get(key) }.getOrNull()
            if (wire != null && wire.isNotEmpty() && runCatching { social.ingestRosterWire(wire) }.getOrDefault(false)) {
                markRelayOk(nodeHex)
                Log.i(TAG, "devroster PULLED ${acct.take(8)} from relay ${nodeHex.take(8)} (dial)")
                authorizeMembership()
                return true
            }
        }
        return false
    }

    /** The hello a friend request or its answer carries: my ordinary one, without the profile photo when
     *  the photo would take it past what a relay accepts in that lane (Apple `inviteHelloBody` parity). */
    private fun inviteHello(): ByteArray? {
        val full = helloPayload(DEFAULT_CIRCLE) ?: return null
        return if (full.size <= uniffi.haven_ffi.friendInviteMaxPayload().toInt()) full else helloPayload(DEFAULT_CIRCLE, photo = false)
    }

    private fun helloPayload(circleId: String, photo: Boolean = true): ByteArray? {
        val name = profile.displayName.ifBlank { "Someone" }
        val circleName = social.circles().firstOrNull { it.id == circleId }?.name ?: "My Circle"
        val bundle = social.myBundle()
        val signed = if (photo) social.mySignedProfile(name, profile.bio, profile.link, profile.avatarB64, profile.emoji)
            else social.myPhotolessProfile(name, profile.bio, profile.link, profile.emoji)
        return Wire.helloPayload(circleId, circleName, bundle, signed)
    }

    /** Mailbox hello key — `haven/mailbox/<circle>/__hello__/<toAcct>/<fromAcct>/<sha256>`, the
     *  layout [pollMailbox] claims on the receiving side (iOS helloMailboxKey parity). Content-
     *  addressed over the hello body: the profile signature is deterministic, so the digest is
     *  stable across sync ticks and re-offers dedupe instead of minting a fresh key per pass. */
    private fun helloMailboxKey(circleId: String, toHex: String, fromHex: String, body: ByteArray): String =
        HavenKeys.helloMailboxKey(circleId, toHex, fromHex, body)

    /** `<relayHex>|<key>` pairs that LANDED. The re-offer skip is per-RELAY, deliberately NOT the
     *  global seen-set: a relay adopted AFTER a hello landed elsewhere must still be offered it,
     *  or the invite sits where the invitee never polls (the late-relay hole). In-memory only —
     *  a re-offer after relaunch is one idempotent content-addressed PUT per relay. */
    private val helloOffered = HashSet<String>()

    /**
     * Store-and-forward a HELLO through every relay serving the circle, for the peer iroh cannot
     * dial (cross-NAT — the lane a circle invite rides when the two networks never touch directly).
     * [toAccountHex] MUST be the member's ACCOUNT hex: every one of their devices claims the
     * account slot at the mailbox ([pollMailbox]'s meAcct check), while a transport/device id can
     * go stale with a re-minted bundle and strand the invite. iOS SharedStore.putHello parity,
     * plus the iroh-dial rung so a NAS relay that announces no HTTP interface still carries it.
     */
    private suspend fun putHelloMailbox(circleId: String, toAccountHex: String, hello: ByteArray) {
        val to = toAccountHex.trim().lowercase()
        if (to.length != 64) return
        if (to == nodeIdHex.lowercase()) return   // never hello ourselves
        val key = helloMailboxKey(circleId, to, nodeIdHex, hello)
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        for (nodeHex in relaysFor(circleId)) {
            if (nodeHex.startsWith("s3:")) continue   // presign pools carry events; hellos ride relay mailboxes
            val offered = "$nodeHex|$key"
            if (synchronized(helloOffered) { offered in helloOffered }) continue
            var landed = false
            if (hostedHex != null && nodeHex == hostedHex) {
                // Our OWN hosted relay: straight into the local store (no self-dial).
                landed = runCatching { relayHost?.localPut(key, hello) == true }.getOrDefault(false)
            } else {
                // Relay HTTP interface first (the reliable cross-NAT path), else the iroh dial.
                var forbidden = false
                val entry = relayEntries[nodeHex]
                if (entry != null) {
                    for (base in httpUrlsFor(entry)) {
                        val r = relayHttpPut(base, entry.httpToken, key, hello)
                        if (r.isSuccess) { markRelaySeen(nodeHex); landed = true; break }
                        // Refused = the relay doesn't know this device yet. The iroh path runs the
                        // same membership gate, so don't burn a dial on it — publish the roster
                        // (noteRefused → heal) and let the next tick's re-offer land.
                        if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "hello put"); forbidden = true; break }
                        markHttpUrlBad(base)
                    }
                }
                if (!landed && !forbidden) {
                    val client = relayClientFor(nodeHex) ?: continue
                    runCatching { client.put(key, hello) }
                        .onSuccess { markRelayOk(nodeHex); landed = true }
                        .onFailure { Log.d(TAG, "hello mailbox put failed ($nodeHex): ${it.message}"); relayFailed(nodeHex) }
                }
            }
            if (landed) {
                synchronized(helloOffered) {
                    if (helloOffered.size > 4000) helloOffered.clear()   // bound (tiny in practice)
                    helloOffered.add(offered)
                }
                markMailboxSeen(key)   // our own poll must not re-download our own hello
                Log.i(TAG, "hello mailbox-put to=${to.take(8)} circle=${circleId.take(12)} relay=${nodeHex.take(8)}")
            }
        }
    }

    /**
     * Expand a compose-time media list with `thumb:` pairing markers for photos whose tiny
     * companion was minted at attach time (LocalMedia.store). The marker joins the SIGNED list —
     * same pattern as `poster:` — so old clients simply ignore it. The bare thumb ref is
     * deliberately NOT listed: receivers learn it from the marker, so a legacy carousel never
     * shows a duplicate tiny slide. Apple FeedStore.withThumbMarkers parity.
     */
    private fun withThumbMarkers(media: List<String>): List<String> {
        if (media.isEmpty()) return media
        val out = ArrayList(media)
        for (ref in media) {
            if (!ref.startsWith("img_")) continue
            if (MediaVariants.thumbFor(ref, media) != null) continue
            val t = LocalMedia.thumbCompanion(ref) ?: continue
            if (LocalMedia.has(t)) out.add(MediaVariants.thumbMarker(ref, t))
        }
        return out
    }

    /**
     * Expand a compose-time media list with `preview:` markers for photos whose 512px AVIF was
     * minted at attach time.
     *
     * Same shape and reasoning as [withThumbMarkers]: the marker joins the SIGNED list so old
     * clients ignore it, and the bare preview ref is deliberately not listed so a legacy carousel
     * never shows a duplicate slide. This is what makes a photo sendable off-grid at all — without
     * the marker there is nothing small enough to cross. Apple `withPreviewMarkers` parity.
     */
    private fun withPreviewMarkers(media: List<String>): List<String> {
        if (media.isEmpty()) return media
        val out = ArrayList(media)
        for (ref in media) {
            if (!ref.startsWith("img_")) continue
            if (MediaVariants.previewFor(ref, media) != null) continue
            val p = LocalMedia.previewCompanion(ref) ?: continue
            if (LocalMedia.has(p)) out.add(MediaVariants.previewMarker(ref, p))
        }
        return out
    }

    /** Queue a just-authored event's media for relay backup: PRIORITY lane (ahead of any backfill
     *  backlog), thumbs first, then posters, then content — so the placeholder-feeding bytes land
     *  before the big blobs start. Apple FeedStore.enqueueAuthoredMedia parity. */
    private fun enqueueAuthoredMedia(circleId: String, media: List<String>) {
        QaStats.authoredEnqueued(media)   // upload-before-broadcast evidence (DEBUG qa dump)
        val refs = MediaVariants.allPreviews(media) + MediaVariants.allThumbs(media) + MediaVariants.uploadOrder(media)
        authoredMediaQueued(circleId, refs)
        for (ref in refs) enqueueBackup(circleId, ref, priority = true)
    }

    /** Author a post in a circle and broadcast the sealed event to its members. Returns the authored
     *  event id (null when the engine refused it, the id could not be read back, or this was handed to the
     *  author lane from the main thread). [createdAt] overrides the timestamp (multi-circle staggering). */
    fun post(circleId: String, body: String, media: List<String> = emptyList(),
             music: uniffi.haven_ffi.TrackRefFfi? = null, retentionSecs: ULong? = null,
             onPublished: (() -> Unit)? = null, createdAt: ULong? = null): String? {
        if (body.isBlank() && media.isEmpty() && music == null) return null
        if (authorOffMain { post(circleId, body, media, music, retentionSecs, onPublished, createdAt) }) return null
        val withThumbs = withPreviewMarkers(withThumbMarkers(media))
        val ts = createdAt ?: nowMs()
        val env = runCatching {
            // retentionSecs != null → a disappearing post (auto-expires in the feed reducer, iOS parity).
            social.post(circleId, CircleEmojiStore.rewrite(circleId, body), withThumbs, music, retentionSecs, false, false, ts)
        }.getOrNull() ?: return null
        // Read back the engine-derived id of the post just authored so the sealed banner carries `p`
        // (exact tap route on the recipient — Apple FeedStore.post parity). Best-effort: null keeps
        // the legacy circle route.
        val postId = runCatching { social.lastAuthoredEventId(circleId, ts) }.getOrNull()
        // UPLOAD BEFORE BROADCAST (Apple parity): queue the media for the relay BEFORE the event
        // goes out, so receivers' first relay lookup races a running upload rather than one that has
        // not started — and they are not driven to ask this phone for the bytes directly.
        val held = holdIfUnwatchable(circleId, postId, env, body, withThumbs, story = false)
        enqueueAuthoredMedia(circleId, withThumbs)   // serialized priority lane: thumbs → posters → blobs
        QaStats.broadcast(postId)
        afterAuthor(circleId, env,
            PushBanner.forPost(circleId, circleName(circleId), body, withThumbs, story = false, postId = postId),
            mineOnly = held, media = withThumbs)
        // A post the engine accepted is Haven's one "significant action" for the rating gates.
        com.blaineam.haven.support.RatingManager.recordSignificantAction(appContext)
        if (onPublished != null) scope.launch(Dispatchers.Main) { onPublished() }
        // "Save my posts to Photos" (per-circle override, falling back to the app-wide default).
        if (media.isNotEmpty() && CircleSettings.saveOwn(circleId))
            scope.launch { media.forEach { MediaSaver.autoSave(appContext, it) } }
        return postId
    }

    sealed class PostedOnce {
        data class Posted(val eventId: String) : PostedOnce()
        data object NotNow : PostedOnce()
        data object CircleGone : PostedOnce()
    }
    /**
     * [post], for one whose sending can be taken up again after a kill ([PostOutbox]). The id of a post comes from its
     * author and [createdAt], so one that is in my history already is not written a second time. Never on main.
     */
    internal fun postOnce(circleId: String, body: String, media: List<String>, music: uniffi.haven_ffi.TrackRefFfi?,
                          retentionSecs: ULong?, createdAt: ULong): PostedOnce {
        if (!ready) return PostedOnce.NotNow
        val circles = runCatching { social.circles().map { it.id } }.getOrNull() ?: return PostedOnce.NotNow
        if (circleId !in circles) return if (circles.isEmpty()) PostedOnce.NotNow else PostedOnce.CircleGone
        fun written() = runCatching { social.lastAuthoredEventId(circleId, createdAt) }.getOrNull()
        written()?.let {
            // Stopped between writing it and noting that down. Queueing its files again changes nothing if they are there.
            enqueueAuthoredMedia(circleId, withPreviewMarkers(withThumbMarkers(media)))
            return PostedOnce.Posted(it)
        }
        return (post(circleId, body, media, music, retentionSecs, createdAt = createdAt) ?: written())
            ?.let { PostedOnce.Posted(it) } ?: PostedOnce.NotNow
    }

    /** Every blob ref [media] will upload when posted: contents plus the thumb/preview/poster/original
     *  companions named inside its markers (bare refs only — markers themselves carry no bytes). */
    internal fun postBlobRefs(media: List<String>): List<String> =
        (MediaVariants.allPreviews(media) + MediaVariants.allThumbs(media) +
            media.mapNotNull { MediaVariants.parsePoster(it)?.second } +
            media.mapNotNull { MediaVariants.parseOriginal(it)?.second } +
            MediaVariants.uploadOrder(media)).distinct().filter { !LocalMedia.isSynthetic(it) }

    /**
     * Seal every attachment of a post for ALL of [circleIds] (first = primary) BEFORE any circle's post
     * or upload job exists. Each blob is one file / one content-addressed relay key / one upload, openable
     * by every selected circle (engine `seal_circle_media_multi`); a blob first sealed for fewer circles is
     * re-sealed for the union (see [LocalMedia.ensureSealedFor]). If a re-sealed blob had already reached
     * a relay (re-posting an old photo), the stale one-circle copy there is overwritten by a forced upload.
     */
    internal fun sealMediaForCircles(circleIds: List<String>, media: List<String>) {
        if (circleIds.size < 2) return
        val withThumbs = withPreviewMarkers(withThumbMarkers(media))
        for (ref in postBlobRefs(withThumbs)) {
            if (!LocalMedia.has(ref)) continue
            when (LocalMedia.ensureSealedFor(ref, circleIds)) {
                LocalMedia.Sealed.RESEALED -> {
                    if (everUploaded(ref)) {
                        forgetBackedUpRef(ref)
                        enqueueBackup(circleIds.first(), ref, force = true, priority = true)
                    }
                }
                LocalMedia.Sealed.FAILED -> Log.w(TAG, "multi-circle post: ${ref.take(10)} could not be sealed for ${circleIds.size} circles")
                LocalMedia.Sealed.ALREADY -> {}
            }
        }
    }

    /**
     * Post ONE composed post into several circles (the long-press "Post to N circles"). Attachments are
     * sealed once for the whole set up front ([sealMediaForCircles]); the post itself is then authored per
     * circle through the ordinary [post] path, so each circle gets its own event, relay scope marker and
     * announcement while the blob is uploaded once. [circleIds] order = authoring order; first = primary.
     */
    fun postToCircles(circleIds: List<String>, body: String, media: List<String> = emptyList(),
                      music: uniffi.haven_ffi.TrackRefFfi? = null, retentionSecs: ULong? = null,
                      onPublished: (() -> Unit)? = null) {
        val ids = circleIds.filter { it.isNotBlank() }.distinct()
        if (ids.isEmpty() || (body.isBlank() && media.isEmpty() && music == null)) return
        if (authorOffMain { postToCircles(ids, body, media, music, retentionSecs, onPublished) }) return
        runCatching { sealMediaForCircles(ids, media) }.onFailure { Log.w(TAG, "multi-circle seal failed", it) }
        // Event id = BLAKE3(author || created_at || kind): copies authored in the same millisecond with the
        // same body would collide, so each circle gets its own created_at (1 ms apart).
        val base = nowMs()
        val members = ArrayList<MultiPostGroups.Member>()
        ids.forEachIndexed { i, id ->
            val eid = post(id, body, media, music, retentionSecs,
                onPublished = if (i == 0) onPublished else null, createdAt = base + i.toULong())
            if (eid != null) members += MultiPostGroups.Member(id, eid)
        }
        // Local-only link so a later edit of any copy reaches the others (see MultiPostGroups).
        if (ids.size > 1) runCatching { MultiPostGroups.register(members) }
    }

    /**
     * After [circleId]/[postId] was edited, author the same edit into every other copy of the same
     * multi-circle post. [stateFor] gives the (media, music, muteVideo) to restate for one sibling, or null
     * to skip it. A sibling whose circle is gone is forgotten; a failing sibling never aborts the rest.
     */
    private fun editSiblings(circleId: String, postId: String, body: String,
                             stateFor: (MultiPostGroups.Member) -> EditCarry.Attachments?) {
        val siblings = MultiPostGroups.siblingsOf(circleId, postId)
        if (siblings.isEmpty()) return
        val live = runCatching { social.circles().map { it.id }.toSet() }.getOrNull()
        for (s in siblings) {
            runCatching {
                if (live != null && s.circleId !in live) { MultiPostGroups.forget(s); return@runCatching }
                val st = stateFor(s) ?: return@runCatching
                val env = social.edit(s.circleId, s.eventId, body, st.media, st.music, st.muteVideo, nowMs())
                afterAuthor(s.circleId, env)
            }.onFailure { Log.w(TAG, "multi-circle edit sibling failed", it) }
        }
    }

    /** Author a post that came from an ARCHIVE IMPORT (Instagram et al) — silent by construction.
     *
     *  An import republishes a whole back-catalogue at once: a 900-post Instagram archive would fire
     *  900 lock-screen banners at every member. That is the one case where the content genuinely is
     *  not news — the owner is backfilling history that is often years old, not saying something
     *  happened just now. So this passes NO banner, which is what [afterAuthor] already turns into a
     *  bannerless content-available wake: the event still delivers, still syncs, still reaches
     *  offline members via the mailbox — only the banner is suppressed.
     *
     *  Deliberately a SEPARATE entry point rather than a `silent` flag on [post]: silence is a
     *  property of importing, not a mode the user can leave switched on, so no normal authoring path
     *  can reach it. Apple `FeedStore.postImported` parity.
     *
     *  [createdAt] is the ORIGINAL capture time in ms (Instagram exports SECONDS — multiply). The
     *  feed orders by it, so backdating is what slots an imported archive into history instead of
     *  heaping it at today's date. */
    fun postImported(circleId: String, body: String, media: List<String> = emptyList(),
                     music: uniffi.haven_ffi.TrackRefFfi? = null, story: Boolean = false,
                     createdAt: ULong) {
        if (body.isBlank() && media.isEmpty() && music == null) return
        val withThumbs = withPreviewMarkers(withThumbMarkers(media))
        val env = runCatching {
            social.post(circleId, CircleEmojiStore.rewrite(circleId, body), withThumbs, music, null, story, false, createdAt)
        }.getOrNull() ?: return
        enqueueAuthoredMedia(circleId, withThumbs)   // upload before broadcast
        afterAuthor(circleId, env, banner = null, bulk = true)   // null banner → silent wake
        // Coalesce the feed's recompose. afterAuthor bumps feedVersion per post, which is right for
        // one post and wrong for three hundred: an import would recompose the circle screen 372
        // times in a row. Apple hit exactly this and throttles its feed rebuild during an import
        // for the same reason. The bump is not skipped, only slowed — posts still appear as they
        // land, roughly twice a second instead of as fast as the importer can write.
        importFeedBump()
    }

    /** Whether a coalesced state write is already scheduled. */
    private var persistPending = false

    /**
     * Write the engine state at most once every few seconds instead of once per authored post.
     *
     * Safe precisely because the importer checkpoints its own progress separately: if the app dies
     * between writes, the resume picks up from the last completed item and re-authors at most a
     * couple of posts, which the engine dedupes by event id anyway.
     */
    private fun persistCoalesced() {
        if (persistPending) return
        persistPending = true
        scope.launch(Dispatchers.IO) {
            kotlinx.coroutines.delay(PERSIST_COALESCE_MS)
            persistPending = false
            persist()
        }
    }

    /** Backgrounding (MainActivity.onStop): land a coalesced import write that is still waiting out
     *  its delay. Every other mutation already persists synchronously before anything is sent. */
    fun flushPendingPersist() {
        if (!ready || !persistPending) return
        persistPending = false
        scope.launch(Dispatchers.IO) { persist() }
    }

    /** Last coalesced import bump, and whether one is already pending. */
    private var lastImportBumpMs = 0L
    private var importBumpPending = false

    /**
     * Bump the feed at most ~2x/second while an import runs.
     *
     * A trailing bump is always scheduled when one is throttled away, so the LAST post of an import
     * is never the one whose recompose gets dropped — which would leave the feed a post short until
     * something else happened to touch it.
     */
    private fun importFeedBump() {
        val now = System.currentTimeMillis()
        if (now - lastImportBumpMs >= IMPORT_BUMP_MS) {
            lastImportBumpMs = now
            scope.launch(Dispatchers.Main) { feedVersion.value++ }
            return
        }
        if (importBumpPending) return
        importBumpPending = true
        scope.launch(Dispatchers.Main) {
            kotlinx.coroutines.delay(IMPORT_BUMP_MS)
            importBumpPending = false
            lastImportBumpMs = System.currentTimeMillis()
            feedVersion.value++
        }
    }

    /** Build a portable track reference from a shared streaming link (YouTube/Spotify/etc.). */
    fun trackFromLink(url: String, title: String, artist: String): uniffi.haven_ffi.TrackRefFfi =
        uniffi.haven_ffi.TrackRefFfi(
            catalogId = url, title = title.ifBlank { "Shared track" },
            artist = artist, artworkUrl = "", durationMs = 0UL,
        )

    /** Post a story (a post with the story flag + 24h retention; auto-expires). [circleId] lets a
     *  caller aim it at a specific circle (qa-cmd `circle_id`); the UI's story path stays default. */
    /**
     * Give a VIDEO story its poster still — parity with Apple `CameraView.withPosterCompanions`.
     *
     * A story carries ONE media ref (each clip is its own story), so a video story published as a
     * bare `vid_` ref leaves three things with nothing to work with:
     *  - the viewer has no still to draw and spins for as long as the whole clip takes to transfer;
     *  - [enqueueAuthoredMedia] uploads posters/thumbs AHEAD of big blobs so the placeholder bytes
     *    land first — with no poster there are none;
     *  - data-saver prefetch skips full videos by contract and falls back to the declared poster.
     *
     * Idempotent: a ref that already declares a poster passes through, non-video refs are untouched.
     */
    private fun withPosterCompanions(circleId: String, refs: List<String>): List<String> {
        val out = ArrayList<String>()
        for (ref in refs) {
            if (!LocalMedia.isVideo(ref) || MediaVariants.posterFor(ref, refs) != null) { out.add(ref); continue }
            LocalMedia.ensurePosterImage(circleId, ref)?.let { poster ->
                out.add(poster)
                out.add(MediaVariants.posterMarker(ref, poster))
            }
            out.add(ref)
        }
        return out
    }

    fun postStory(body: String, mediaId: String?, music: uniffi.haven_ffi.TrackRefFfi? = null,
                  circleId: String = DEFAULT_CIRCLE) {
        if (body.isBlank() && mediaId == null && music == null) return
        if (authorOffMain { postStory(body, mediaId, music, circleId) }) return
        val media = withPosterCompanions(circleId, withPreviewMarkers(withThumbMarkers(listOfNotNull(mediaId))))
        val ts = nowMs()
        val env = runCatching {
            social.post(circleId, body, media, music, 86_400UL, true, false, ts)
        }.getOrNull() ?: return
        val postId = runCatching { social.lastAuthoredEventId(circleId, ts) }.getOrNull()   // best-effort `p` tag (see `post`)
        val held = holdIfUnwatchable(circleId, postId, env, body, media, story = true)
        enqueueAuthoredMedia(circleId, media)   // priority lane, BEFORE the broadcast: the story's blob beats any backfill
        afterAuthor(circleId, env,
            PushBanner.forPost(circleId, circleName(circleId), body, media, story = true, postId = postId),
            mineOnly = held, media = media)
    }

    /** React / unreact / comment on a post — author + broadcast, same as a post. */
    fun react(circleId: String, postId: String, emoji: String) {
        if (authorOffMain { react(circleId, postId, emoji) }) return
        val env = runCatching { social.react(circleId, postId, emoji, nowMs()) }.getOrNull() ?: return
        afterAuthor(circleId, env, PushBanner.forReaction(emoji, circleId, postId), media = AlertHold.reactionMedia(emoji))
    }

    fun unreact(circleId: String, postId: String, emoji: String) {
        if (authorOffMain { unreact(circleId, postId, emoji) }) return
        val env = runCatching { social.unreact(circleId, postId, emoji, nowMs()) }.getOrNull() ?: return
        afterAuthor(circleId, env)   // retracting carries no news — silent wake only
    }

    /** Add a custom emoji to the circle's shared set. [ref] is the already-stored sealed image; the
     *  image is queued for upload BEFORE the event goes out (receivers then find it). False = the
     *  engine refused it (bad name, over caps, unknown circle). */
    fun addEmoji(circleId: String, name: String, ref: String, animated: Boolean, w: Int, h: Int, bytes: Long): Boolean {
        val env = runCatching {
            social.addEmoji(circleId, name, ref, animated, w.toUInt(), h.toUInt(), bytes.toULong(), nowMs())
        }.getOrNull() ?: return false
        authoredMediaQueued(circleId, listOf(ref))
        enqueueBackup(circleId, ref, priority = true)
        afterAuthor(circleId, env)
        CircleEmojiStore.invalidate(circleId)
        return true
    }

    /** Remove a custom emoji you added. */
    fun removeEmoji(circleId: String, name: String): Boolean {
        val env = runCatching { social.removeEmoji(circleId, name, nowMs()) }.getOrNull() ?: return false
        afterAuthor(circleId, env)
        CircleEmojiStore.invalidate(circleId)
        return true
    }

    /** React with a GIF: the (already stored, sealed) image goes to the relay first, then `gif:<ref>`. */
    fun reactGif(circleId: String, postId: String, ref: String) {
        authoredMediaQueued(circleId, listOf(ref))
        enqueueBackup(circleId, ref, priority = true)
        react(circleId, postId, "gif:$ref")
    }

    fun comment(circleId: String, postId: String, body: String, media: List<String> = emptyList()) {
        // A media-only reply (a photo or a voice note with no text) is valid — iOS allows it too.
        if (body.isBlank() && media.isEmpty()) return
        if (authorOffMain { comment(circleId, postId, body, media) }) return
        val env = runCatching { social.comment(circleId, postId, CircleEmojiStore.rewrite(circleId, body), media, nowMs()) }.getOrNull() ?: return
        authoredMediaQueued(circleId, media)
        media.forEach { enqueueBackup(circleId, it, priority = true) }   // before the broadcast; a fresh reply's media beats backfill
        afterAuthor(circleId, env, PushBanner.forComment(body, circleId, circleName(circleId), postId), media = media)
    }

    /**
     * Edit your own post or message — text only. Attachments are carried through untouched.
     *
     * An Edit event RESTATES the whole item: the reducer overwrites body/media/music/muteVideo from
     * it rather than merging (`haven-p2p/src/social.rs`, `EventKind::Edit`). That is deliberate —
     * it is what lets re-optimize re-point an item at smaller bytes ([applyReoptimized]) — but it
     * means anything the edit does not carry forward is DELETED, for the author and for every
     * member of the circle, permanently.
     *
     * So this reads the attachments back off the item instead of taking them from the caller. The
     * previous signature defaulted them to `emptyList()`/`null`/`false` and trusted each editor to
     * remember; the post editor did, the DM editor did not, and editing a message's text deleted
     * its photo and its track for everyone in the thread. Nothing a text editor can pass should be
     * able to do that, so it can no longer pass anything: a caller that means to REPLACE media
     * calls [social].edit directly, the way [applyReoptimized] does.
     *
     * Blocking (feed() re-opens every envelope in the circle) — same as the other author paths.
     */
    /**
     * Edit a post's FULL contents — text, attachments, song and video-sound choice.
     *
     * The text-only [editPost] above carries the old attachments through [EditCarry] precisely so a
     * caller cannot lose them by forgetting. This overload is for the editor that means to change
     * them, and it is explicit for the same reason: passing every field is what makes "this edit
     * intends to replace the media" a statement rather than an oversight.
     *
     * Blocking off main, like every other author path here; from main it is handed to the author lane.
     */
    fun editPostFull(
        circleId: String,
        postId: String,
        body: String,
        media: List<String>,
        music: TrackRefFfi?,
        muteVideo: Boolean,
    ) {
        if (authorOffMain { editPostFull(circleId, postId, body, media, music, muteVideo) }) return
        // A multi-circle post: seal any new attachment for the whole group's circle set first, exactly as
        // postToCircles does, so every copy's circle can open it.
        val siblings = MultiPostGroups.siblingsOf(circleId, postId)
        if (siblings.isNotEmpty()) runCatching {
            sealMediaForCircles((listOf(circleId) + siblings.map { it.circleId }).distinct(), media)
        }.onFailure { Log.w(TAG, "multi-circle edit seal failed", it) }
        val env = runCatching {
            social.edit(circleId, postId, CircleEmojiStore.rewrite(circleId, body), media, music, muteVideo, nowMs())
        }.getOrNull() ?: return
        afterAuthor(circleId, env)
        editSiblings(circleId, postId, body) { EditCarry.Attachments(media, music, muteVideo) }
    }

    fun editPost(circleId: String, postId: String, body: String) {
        if (authorOffMain { editPost(circleId, postId, body) }) return
        // viewerRetentionSecs null: retention only hides items from MY feed. Resolving through a
        // filtered feed would miss an item the viewer can no longer see and fall back to "wipe".
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        // No match means we could not read what to preserve. Dropping the edit is the safe failure:
        // the user retypes, versus the attachments being gone from everyone's device.
        val keep = EditCarry.forEvent(feed, postId) ?: return
        val env = runCatching {
            social.edit(circleId, postId, CircleEmojiStore.rewrite(circleId, body), keep.media, keep.music, keep.muteVideo, nowMs())
        }.getOrNull() ?: return
        afterAuthor(circleId, env)
        // Text-only edit of a multi-circle post: each sibling keeps ITS OWN attachments.
        editSiblings(circleId, postId, body) { s ->
            val f = runCatching { social.feed(s.circleId, nowMs(), null) }.getOrDefault(emptyList())
            EditCarry.forEvent(f, s.eventId)
        }
    }

    // ---- Re-optimize media I already shared ----------------------------------------------------
    //
    // These two live here rather than in MediaReoptimizer.kt only because `social`, `afterAuthor` and
    // `enqueueBackup` are private to this object. Everything else about the feature — deciding what
    // needs rewriting, encoding it, driving the UI — is in that file. iOS parity:
    // FeedStore.reoptimizeTargets / applyReoptimized.

    /**
     * Every post and comment I AUTHORED that carries real media, across every circle including DMs.
     *
     * AUTHORED, because re-optimizing means re-publishing: [applyReoptimized] writes an Edit event,
     * and an Edit is signed by the author and rejected by the reducer unless the signer matches
     * (`haven-p2p/src/social.rs`: `if it.author == e.author`). I cannot re-point someone else's post
     * at new bytes and must not be able to. So this shrinks what I put INTO my circles; media others
     * sent me is left exactly as it arrived — the local caps and the orphan sweep are the answer there.
     *
     * Stories are excluded: they expire on their own, so rewriting one spends an encode and a
     * re-upload on bytes that are about to be dropped anyway. Unsent (retracted) items too.
     *
     * Blocking (feed() re-opens every envelope) — call off the main thread.
     */
    fun reoptimizeTargets(): List<MediaReoptimizer.Target> {
        if (!ready) return emptyList()
        val out = ArrayList<MediaReoptimizer.Target>()
        val now = nowMs()
        val liveStories = HashSet<String>()
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            // viewerRetentionSecs null: retention hides old posts from MY feed, but they are still
            // live on everyone else's devices and still costing them the old bytes.
            for (item in runCatching { social.feed(c.id, now, null) }.getOrDefault(emptyList())) {
                if (item.story) liveStories.add(item.id)
                if (item.isMe && !item.unsent && !item.story && item.media.isNotEmpty()) {
                    out.add(MediaReoptimizer.Target(c.id, item.id, item.body, item.media,
                        item.music, item.muteVideo, item.createdAt.toLong()))
                }
                for (cm in item.comments) {
                    if (cm.isMe && !cm.unsent && cm.media.isNotEmpty()) {
                        out.add(MediaReoptimizer.Target(c.id, cm.id, cm.body, cm.media,
                            null, false, cm.createdAt.toLong()))
                    }
                }
            }
        }
        // Live stories expire by themselves; a story saved to my profile does not.
        for (k in KeptStoriesStore.all()) {
            if (k.id !in liveStories && k.media.isNotEmpty()) {
                out.add(MediaReoptimizer.Target(DEFAULT_CIRCLE, k.id, k.body, k.media,
                    null, false, k.createdAt, keptStory = true))
            }
        }
        return out
    }

    /**
     * Re-point one of my posts/comments at the newly-encoded refs and re-share it.
     *
     * This is an ordinary Edit — the same event the edit sheet writes when you change a caption. The
     * reducer keeps the item's id, author, thread position and ORIGINAL createdAt and touches only
     * body/media/music, so nobody's feed reorders. The new blob is then queued for the relay exactly
     * as a fresh post's would be, so members who are offline right now still find it waiting.
     *
     * NOT SILENT-FLAGGED, because on Android there is nothing to flag: unlike iOS, the author path
     * ([afterAuthor]) sends no push and seals no banner — the *recipient* decides, in [notifyInbound],
     * which is gated on the circle's newest INBOUND item being under 10 minutes old AND not already
     * notified under its (unchanged) event id. A re-shared old post satisfies neither, so it cannot
     * raise a banner. Marking it on the wire would mean a new frame or a new field, which this feature
     * is explicitly not allowed to invent.
     *
     * Deliberately does NOT delete the old blob. A member who is offline right now still holds the
     * PRE-edit post naming the old ref; deleting the bytes hands them a permanently broken post. The
     * old bytes retire the ordinary way, via the weekly orphan sweep ([cleanupUnusedMedia]), which
     * already skips anything a live event references and gives partials a grace window. The saving
     * lands slightly later; nothing breaks in the gap.
     */
    fun applyReoptimized(target: MediaReoptimizer.Target, media: List<String>): Boolean {
        if (!ready) return false
        if (target.keptStory) {
            // No event is left to edit: the saved snapshot is what changes, and self-sync carries it.
            if (!KeptStoriesStore.replaceMedia(target.eventId, media)) return false
            media.forEach { enqueueBackup(target.circleId, it, mine = true) }
            return true
        }
        val env = runCatching {
            social.edit(target.circleId, target.eventId, target.body, media,
                target.music, target.muteVideo, nowMs())
        }.getOrNull() ?: return false
        afterAuthor(target.circleId, env)
        media.forEach { enqueueBackup(target.circleId, it, mine = true) }
        return true
    }

    /** Unsend (delete) your own post; broadcasts the unsend event. */
    // MARK: - Lazy history (Wire.HISTORY_REQ), parity with iOS
    //
    // Adding someone used to hand them everything. The first page is what they need; the rest is a
    // backlog they may never scroll to, so it is fetched when they get there. The reply is ordinary
    // EVENT frames, so only the ask is new and the receiving side is the path that already ingests
    // and deduplicates. The periodic full re-send stays as the backstop — a dropped or unanswered
    // page cannot strand anyone.

    /** Events a new member gets up front, and the size of each page fetched afterwards. */
    val HISTORY_PAGE_SIZE: UInt = 60u

    /** Cursor last asked for per circle — scrolling past the end must not re-ask the same page. */
    private val historyAskedBefore = HashMap<String, ULong>()

    /** Ask this circle's members for the page of history older than the oldest post we hold. */
    fun requestOlderHistory(circleId: String, oldestCreatedAt: ULong) {
        if (oldestCreatedAt == 0uL) return
        synchronized(historyAskedBefore) {
            if (historyAskedBefore[circleId] == oldestCreatedAt) return
            historyAskedBefore[circleId] = oldestCreatedAt
        }
        val me = runCatching { social.myNodeHex() }.getOrNull() ?: return
        val payload = Wire.historyReqPayload(me, oldestCreatedAt, circleId)
        for (c in contacts) sendFrame(Wire.HISTORY_REQ, payload, c.idHex)
        Log.d(TAG, "history: asked for the page before $oldestCreatedAt in $circleId")
    }

    /** Someone asked for the page of MY history older than their cursor. */
    private fun handleHistoryRequest(body: ByteArray) {
        val req = Wire.parseHistoryReq(body) ?: return
        // Members only. The reply is sealed to the circle epoch regardless, so a stranger could not
        // open it — but there is no reason to spend the sealing on them, and an unbounded
        // stranger-triggered re-seal is a free CPU drain.
        if (!isContact(req.requesterHex)) return
        val page = runCatching {
            social.syncEnvelopesPage(req.circleId, req.beforeMs, HISTORY_PAGE_SIZE)
        }.getOrDefault(emptyList())
        durableKeyState()
        Log.d(TAG, "history: serving ${page.size} envelopes before ${req.beforeMs} in ${req.circleId}")
        for (env in page) sendFrame(Wire.EVENT, Wire.eventPayload(req.circleId, env), req.requesterHex)
    }

    // MARK: - Duplicate import cleanup (parity with iOS FeedStore.sweepDuplicateImports)

    /// Whether this app session has already swept — the duplicates are historical, so once is enough.
    private var sweptDuplicates = false

    /// Withdraw posts this device published more than once, keeping the oldest of each.
    ///
    /// The importer is idempotent now, but that does nothing about copies already in the feed, and
    /// asking someone to delete two hundred posts by hand is not a fix. The RULE lives in
    /// [PostDedupe] and is shared with iOS byte for byte — both platforms sweep the same circle, so a
    /// disagreement would have one device withdrawing posts the other keeps.
    ///
    /// Unsend rather than a local hide: the duplicates went out to the circle, so they have to be
    /// withdrawn from it.
    fun sweepDuplicateImportsOnce(circleId: String) {
        if (sweptDuplicates) return
        sweptDuplicates = true
        scope.launch(Dispatchers.IO) {
            val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
            val mine = feed.filter { it.isMe && !it.unsent && !it.story }.sortedBy { it.createdAt }
            if (mine.isEmpty()) { sweptDuplicates = false; return@launch }   // nothing loaded yet — try again
            val candidates = mine.map { item ->
                val refs = MediaVariants.displayRefs(item.media)
                PostDedupe.Candidate(
                    id = item.id,
                    createdAt = item.createdAt,
                    body = item.body,
                    mediaCount = refs.size,
                    mediaHash = refs.firstNotNullOfOrNull { visualHash(it, item.media) },
                )
            }
            val doomed = PostDedupe.duplicates(candidates)
            if (doomed.isEmpty()) {
                Log.d(TAG, "dedupe: nothing duplicated across ${candidates.size} of my posts")
                return@launch
            }
            Log.d(TAG, "dedupe: withdrawing ${doomed.size} duplicate posts of ${candidates.size}")
            for (id in doomed) runCatching { unsendPost(circleId, id) }
        }
    }

    /// What a post's first picture LOOKS like, or null when it cannot be read.
    ///
    /// A VIDEO's own ref has no still, so its poster stands in — without that, exactly the posts an
    /// archive is full of fall back to comparing captions, and imported captions are often empty.
    private fun visualHash(ref: String, media: List<String>): ULong? {
        val imageRef = MediaVariants.posterFor(ref, media) ?: ref
        val bmp = runCatching { LocalMedia.thumbnail(imageRef, 64) }.getOrNull() ?: return null
        return PerceptualHash.dHash(bmp)
    }

    fun unsendPost(circleId: String, postId: String) {
        if (authorOffMain { unsendPost(circleId, postId) }) return
        val media = shownMedia(circleId).filterKeys { it == postId }.values.flatten()   // before: taking it back empties it
        val env = runCatching { social.unsend(circleId, postId, nowMs()) }.getOrNull() ?: return
        if (media.isNotEmpty()) {   // the pill stops counting its uploads, unless something else shows the same media
            val still = shownMedia(circleId).values.flatten().toSet()
            for (ref in media.toSet() - still) authoredMediaLanded(ref, circleId)
        }
        if (HeldPostStore.take(postId) != null) syncHeldEvents()   // never announce what I took back
        afterAuthor(circleId, env)
    }

    /**
     * File a report against a post/message (decentralized moderation — docs/MODERATION.md): hide
     * it locally right away (the reporter never sees it again), broadcast the sealed report to the
     * whole circle, and append a content-free identity-vs-identity entry to the developer ledger.
     * Returns the reported author's FULL node hex (resolved by the core from the event log) so the
     * caller can offer block-in-the-same-motion.
     */
    fun report(circleId: String, target: String, reason: String, comment: String): String? {
        val env = runCatching { social.report(circleId, target, reason, comment, nowMs()) }.getOrNull() ?: return null
        afterAuthor(circleId, env)
        HiddenStore.hide(target)
        val author = runCatching { social.reports(circleId) }.getOrDefault(emptyList())
            .firstOrNull { it.target == target }?.author
        // The ledger row is account-signed (worker verifies against the account node id). A seedless
        // device holds no account key, so it files the in-circle report (above) but not the ledger row
        // — the primary owns account-signed artifacts (D10). Every seeded member can still ledger it.
        core.account?.let { ModerationLedger.report(it, author ?: "", reason) }
        return author
    }

    /** Reports filed in a circle by ANY member, grouped by the reported event id. Circles have no
     *  owner — every member sees every report and acts with the power they already hold. */
    fun reports(circleId: String): Map<String, List<uniffi.haven_ffi.ReportFfi>> =
        runCatching { social.reports(circleId) }.getOrDefault(emptyList()).groupBy { it.target }

    // ---- Sending friends a video once they can play it (Apple FeedStore "announce" parity) -------

    /** The relays [circleId]'s friends read. Includes one that is refusing us for now ([relaysFor]
     *  skips it): that is no reason to call the circle relay-less and send a post early. */
    private fun circleMediaReaders(circleId: String): List<String> {
        val out = LinkedHashSet((relayNodes[circleId] ?: emptyList()).filter { isRelayActive(it) })
        if (defaultRelayHex.isNotEmpty() && isRelayActive(defaultRelayHex) &&
            circleInheritsRelay(circleId, defaultRelayHex)) out.add(defaultRelayHex)
        if (out.isEmpty() && !relayNodes.containsKey(circleId)) out.addAll(circleFallbackRelays(circleId))
        return out.toList()
    }

    /** Every node id my in-process relay goes by. It shares the node's endpoint, so the device id
     *  names it even before hosting has started in this process. */
    private fun myRelayIds(): Set<String> = listOfNotNull(
        ownHostedRelayHex(),
        runCatching { social.myDeviceNodeHex() }.getOrNull(),
        runCatching { social.myNodeHex() }.getOrNull(),
    ).filter { it.isNotEmpty() }.toSet()

    /** Can a friend fetch every video of this post now (or is there no relay to wait for)? */
    private fun friendsCanWatch(circleId: String, videos: List<String>): Boolean {
        val relays = circleMediaReaders(circleId)
        // A bucket-only circle with nowhere to put media has nothing to wait for either.
        val hasRelay = relays.isNotEmpty() || (Presign.hasBootstrap(circleId) && mediaRelaysFor(circleId).isNotEmpty())
        val mine = myRelayIds()
        return HeldPostPolicy.watchable(videos, hasRelay) { ref -> videoReadable(ref, relays, mine) }
    }

    private fun videoReadable(ref: String, relays: List<String>, mine: Set<String>): Boolean {
        ensureLedger()
        val holders = synchronized(backedUp) {
            backedUp.filter { it.substringAfterLast('|') == ref }.map { it.substringBeforeLast('|') }.toSet()
        }
        return HeldPostPolicy.friendReadable(relays, mine, holders)
    }

    /** Hold a just-authored post whose video friends cannot play yet. True when held: the caller then
     *  sends it to my own devices only. Call BEFORE queueing its uploads and before persisting. */
    private fun holdIfUnwatchable(circleId: String, eventId: String?, env: ByteArray, body: String,
                                  media: List<String>, story: Boolean): Boolean {
        val videos = HeldPostPolicy.videos(media)
        if (eventId == null || videos.isEmpty() || friendsCanWatch(circleId, videos)) return false
        val members = runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())
        HeldPostStore.add(HeldPost(eventId, circleId, env, members, body, media, story))
        syncHeldEvents()   // before anything can export it
        val now = System.currentTimeMillis()
        for (ref in videos) heldReofferedAt[ref] = now
        return true
    }

    private val heldSyncLock = Any()

    /** Tell the engine which posts no sync, catch-up or backfill may hand to a friend yet. The list is
     *  read inside the lock, so a slower caller can never replace a newer list with an older one. */
    private fun syncHeldEvents() {
        synchronized(heldSyncLock) {
            runCatching { social.setHeldEvents(HeldPostStore.ids()) }
                .onFailure { Log.e(TAG, "setHeldEvents failed", it) }
        }
    }

    private val heldReofferedAt = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /** Send friends whatever has become watchable. Run when an upload lands, on the heartbeat, from
     *  the background worker and at start. */
    fun releaseWatchablePosts() {
        if (!ready || HeldPostStore.items.isEmpty()) return
        val circles = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        for (post in HeldPostStore.items) {
            // A circle I left or deleted: there is nobody to tell. (An empty list is an engine that
            // could not answer, not proof the circle is gone.)
            if (circles.isNotEmpty() && post.circleId != DEFAULT_CIRCLE && post.circleId !in circles) {
                if (HeldPostStore.take(post.eventId) != null) syncHeldEvents()
                continue
            }
            val videos = HeldPostPolicy.videos(post.media)
            if (friendsCanWatch(post.circleId, videos)) announceHeldPost(post.eventId)
            else reofferHeldVideos(post.circleId, videos)
        }
        // Still waiting: someone who walks up can have it directly.
        if (HeldPostStore.items.isNotEmpty()) {
            lookForNearby()
            sendHeldPostsNearby()
        }
    }

    // ---- Friends who are right here (Apple FeedStore parity) -------------------------------------

    /** The targeted nearby route. A var so a JVM test can put a fake link in its place. */
    internal var nearbyLink: NearbyLink = NearbyTransport

    private fun accountHexOrNull(): String? = runCatching { social.myNodeHex() }.getOrNull()

    /** A friend (never me, never blocked) with a device on the nearby link. */
    private fun isNearbyFriend(hex: String): Boolean =
        nearbyLink.isConnected(hex) && isContact(hex) && !blocked.contains(hex) &&
            !hex.equals(accountHexOrNull(), ignoreCase = true)

    /** The nearby friend who wrote the post that carries [ref], if any. */
    private fun nearbyAuthor(ref: String): String? {
        val short = synchronized(mediaRefAuthor) { mediaRefAuthor[ref] } ?: return null
        if (short == SELF_AUTHOR || short.isEmpty()) return null
        val hex = contacts.toList().firstOrNull { it.idHex.startsWith(short) }?.idHex ?: return null
        return hex.takeIf { isNearbyFriend(it) }
    }

    private fun sendNearbyAsync(accountHex: String?, frame: ByteArray) {
        if (accountHex == null || !nearbyLink.isConnected(accountHex)) return
        scope.launch { runCatching { nearbyLink.sendTo(accountHex, frame) } }
    }

    /** Keep nearby search going while something is waiting to cross. Starts it only the way launch
     *  does (wanted, and permissions already granted), so it never prompts. */
    private fun lookForNearby() {
        if (!isForeground || HeavyWorkMonitor.current.suspendHeavyIO) return
        runCatching {
            if (NearbyTransport.active) NearbyTransport.ensureSearching() else restoreNearbyIfWanted()
        }
    }

    private val heldNearby = HeldNearby.Ledger()

    /** Give friends who are right here what is still waiting for a relay: the media first, then the
     *  post. Beside the upload, not after it. Once per friend; an interrupted send is retried. */
    private fun sendHeldPostsNearby() {
        if (!HeavyWorkMonitor.current.nearbyServingAllowed) return
        for (post in HeldPostStore.items) {
            // Only who is a member NOW as well as when I posted.
            val now = runCatching { social.contactNodeIds(post.circleId) }.getOrDefault(emptyList()).toSet()
            for (hex in post.members) {
                if (hex !in now || !isNearbyFriend(hex) || !heldNearby.claim(post.eventId, hex)) continue
                scope.launch {
                    val whole = runCatching { sendHeldNearby(post, hex) }.getOrDefault(false)
                    if (!whole) heldNearby.release(post.eventId, hex)   // try again later
                }
            }
        }
    }

    private suspend fun sendHeldNearby(post: HeldPost, hex: String): Boolean = HeldNearby.send(
        media = (MediaVariants.allPreviews(post.media) + MediaVariants.allThumbs(post.media) +
            MediaVariants.uploadOrder(post.media)).distinct().filterNot { LocalMedia.isSynthetic(it) },
        videos = HeldPostPolicy.videos(post.media),
        hasMedia = { LocalMedia.has(it) },
        sendMedia = { ref ->
            val file = LocalMedia.openForServing(ref)
            if (file == null) false
            else try { sendMediaChunks(ref, file.file, hex, missing = null, toNearby = true) }
            finally { file.release() }
        },
        stillHeld = { HeldPostStore.isHeld(post.eventId) && isNearbyFriend(hex) },
        // The keys that open it (they may be newer than anything this friend has).
        heads = {
            runCatching { social.exportEpochHead(post.circleId) }.getOrDefault(emptyList())
                .also { durableKeyState() }
        },
        post = post.env,
        sendEnvelope = { env ->
            nearbyLink.sendTo(hex, Wire.frame(Wire.EVENT, Wire.eventPayload(post.circleId, env)))
        },
    )

    /** A held video still not readable gets its upload offered again, at most every two minutes. */
    private fun reofferHeldVideos(circleId: String, videos: List<String>) {
        if (HeavyWorkMonitor.current.suspendHeavyIO) return
        val relays = circleMediaReaders(circleId)
        val mine = myRelayIds()
        val now = System.currentTimeMillis()
        for (ref in videos) {
            if (videoReadable(ref, relays, mine) || !LocalMedia.has(ref)) continue
            if (now - (heldReofferedAt[ref] ?: 0L) < HELD_REOFFER_MS) continue
            heldReofferedAt[ref] = now
            enqueueBackup(circleId, ref, priority = true)
        }
    }

    /** Everyone else gets it now, with the usual banner. [HeldPostStore.take] makes it happen once. */
    private fun announceHeldPost(eventId: String) {
        val post = HeldPostStore.take(eventId) ?: return
        syncHeldEvents()
        val payload = Wire.eventPayload(post.circleId, post.env)
        val banner = PushBanner.forPost(post.circleId, circleName(post.circleId), post.body, post.media,
            story = post.story, postId = post.eventId)
        bumpActivity()
        sendToFriendsLive(post.circleId, payload)
        val landed = uploadAuthored(post.circleId, post.env)
        wakeForAuthored(post.circleId, post.env, banner, syncSelf = false, landed = landed, media = post.media)   // my devices had it at once
        broadcastAuthoredNearby(post.circleId, payload)
        scope.launch(Dispatchers.Main) { feedVersion.value++ }
    }

    /** How far the videos of a held post have uploaded; null when nothing is measurable. Reads only
     *  the ledger and the window record (no engine call), so a composable may ask. */
    fun heldUploadFraction(post: HeldPost): Double? {
        val own = ownHostedRelayHex()
        return HeldPostPolicy.uploadFraction(HeldPostPolicy.videos(post.media),
            landed = { isMediaBackedUpRemote(it, own) }, measured = { HeldPostStore.measured(it) })
    }

    /** Persist, bump the feed, and broadcast a freshly-authored sealed envelope to members.
     *  [banner] = the kind-aware push copy for members' lock screens (null → a silent
     *  content-available wake only, e.g. an edit/unsend that carries no news). */
    /**
     * [bulk] = one of MANY posts being authored back to back (an archive import).
     *
     * Two things that are correct for a single post are ruinous three hundred times over:
     *
     *   persist() serialises the ENTIRE engine state and writes it. Per post that is O(n^2) across
     *   an import — by the last one it is re-writing all 372 posts' worth of state, having already
     *   done so 371 times. Bulk coalesces it instead, and the checkpointed importer can afford to,
     *   since a crash costs at most the last couple of seconds of work.
     *
     *   The feedVersion bump recomposes the whole circle screen. Per post that is 372 recompositions
     *   competing with the user's own scrolling — which is exactly why Settings would not scroll and
     *   the feed felt stuck. Bulk leaves the bump to the caller, which throttles it.
     */
    /** [mineOnly] = a held post ([holdIfUnwatchable]): it goes to my own devices alone, and
     *  [releaseWatchablePosts] sends it to everyone else once they can play it. */
    private fun afterAuthor(circleId: String, env: ByteArray, banner: PushBanner.Copy? = null,
                            bulk: Boolean = false, mineOnly: Boolean = false,
                            media: List<String> = emptyList()) {
        bumpActivity()   // I just posted/messaged → keep sync tight
        if (bulk) persistCoalesced() else persist()
        if (!bulk) scope.launch(Dispatchers.Main) { feedVersion.value++ }
        val payload = Wire.eventPayload(circleId, env)
        if (mineOnly) {
            liveDeliverToMyDevices(Wire.EVENT, payload)
            sendNearbyAsync(accountHexOrNull(), Wire.frame(Wire.EVENT, payload))   // my own, never a broadcast
            scope.launch {
                pushSyncSelf(env)
                // The keys that open it can go up now: they say nothing about the post.
                val heads = runCatching { social.exportEpochHead(circleId) }.getOrDefault(emptyList())
                durableKeyState()
                for (head in heads) uploadEvent(circleId, head)
            }
            lookForNearby()
            sendHeldPostsNearby()
            return
        }
        sendToFriendsLive(circleId, payload)
        // Live delivery (D16 Phase 4b): dialTargets deliberately excludes us, so my OTHER devices only
        // ever learned about this from the mailbox poll (30s+, stretching to 180s when idle). Hand it to
        // them now while they're online. Strictly an optimisation — the uploadEvent below is
        // unconditional and stays what a sleeping/not-yet-linked device gets. iOS parity.
        liveDeliverToMyDevices(Wire.EVENT, payload)
        val landed = uploadAuthored(circleId, env)
        wakeForAuthored(circleId, env, banner, syncSelf = true, landed = landed, media = media)
        broadcastAuthoredNearby(circleId, payload)
    }

    private fun sendToFriendsLive(circleId: String, payload: ByteArray) {
        for (idHex in dialTargets(circleId)) sendFrame(Wire.EVENT, payload, idHex)
    }

    /** What no mailbox has yet, per identity ([EventOutbox]). */
    private val outbox: EventOutbox get() = EventOutbox(File(appContext.filesDir, "haven_outbox_${core.nodeIdHex}"))
    /** Mailbox keys a coroutine of this process is busy sending. */
    private val outboxBusy: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    /** Send again what no mailbox has taken: the live retries gave up, or the app was closed before they were done.
     *  Every couple of minutes while the app runs, and from [SyncWorker]. */
    suspend fun drainOutbox() {
        if (!ready || HavenOffline.enabled) return
        val waiting = outbox.list()
        if (waiting.isEmpty()) return
        val circles = runCatching { social.circles().map { it.id }.toSet() }.getOrNull() ?: return
        for ((circleId, entries) in waiting.groupBy { it.circleId }) {
            if (circleId !in circles) {   // left or deleted since
                entries.forEach { outbox.remove(it.key) }
                continue
            }
            if (!hasMailbox(circleId)) continue
            val mine = entries.filter { outboxBusy.add(it.key) }
            if (mine.isEmpty()) continue
            try {
                val heads = runCatching { social.exportEpochHead(circleId) }.getOrDefault(emptyList())
                durableKeyState()
                if (!heads.map { uploadEvent(circleId, it) }.all { it }) continue   // still nobody there
                for (e in mine) {
                    if (!uploadEvent(circleId, e.env)) break
                    outbox.remove(e.key)
                    Log.i(TAG, "outbox: an event of ${circleId.take(16)} reached a mailbox late")
                }
            } finally {
                mine.forEach { outboxBusy.remove(it.key) }
            }
        }
    }

    /** Returns a signal that completes once the event is in the circle's mailbox. */
    private fun uploadAuthored(circleId: String, env: ByteArray): CompletableDeferred<Unit> {
        val inMailbox = CompletableDeferred<Unit>()
        val key = mailboxKey(circleId, env)
        outboxBusy.add(key)
        runCatching { outbox.put(key, circleId, env) }.onFailure { Log.w(TAG, "outbox write failed", it) }
        // Store-and-forward via the circle relay so offline members still get it. The epoch HEAD
        // (roster + current key commit) rides along: with the full-history backfill throttled to
        // daily, a relay-only peer could otherwise pull this event long before the commit that opens
        // it (it would sit in their pending-epoch buffer). Cheap — the commit is cached until the
        // epoch/recipient set changes, and the persisted seen-set dedupes the re-upload. iOS parity.
        // RETRY until the envelope actually LANDS somewhere durable (field bug: one failed
        // attempt — every relay in backoff, or a dead URL — stranded the event until the next
        // launch's backfill; the author had to restart the app for peers to see it). Bounded
        // backoff, ~10 min worst case; attempts are idempotent (content-addressed keys +
        // per-(relay,key) seen skip). Desktop/iOS parity.
        scope.launch {
            // The composer pill counts this event until it lands (or live retries give up) — see
            // [authoredUploads]. Epoch heads ride along but are upkeep, not the user's content.
            uploadStarted(circleId)
            var landed = false
            var failedOnce = false
            try {
                var failed = 0
                val begun = android.os.SystemClock.elapsedRealtime()
                while (true) {
                    var ok = true
                    val heads = runCatching { social.exportEpochHead(circleId) }.getOrDefault(emptyList())
                    durableKeyState()
                    for (head in heads) {
                        ok = uploadEvent(circleId, head, now = true) && ok
                    }
                    val stored = uploadEvent(circleId, env, now = true)
                    if (stored) { inMailbox.complete(Unit); outbox.remove(key) }
                    ok = stored && ok
                    if (ok || android.os.SystemClock.elapsedRealtime() - begun > QuickSend.TRY_FOR_MS) {
                        if (!ok) Log.i(TAG, "uploadEvent: giving up live retries for an authored event in ${circleId.take(16)} — the outbox keeps it")
                        landed = ok
                        break
                    }
                    // Failed once = "Retrying" until it lands (or gives up) — through the retry attempts
                    // too, so the pill doesn't flicker back to "Sending" for each one.
                    if (!failedOnce) { failedOnce = true; uploadRetrying(circleId, true) }
                    kotlinx.coroutines.delay(QuickSend.retryMs(failed++))
                }
            } finally {
                outboxBusy.remove(key)
                if (failedOnce) uploadRetrying(circleId, false)
                uploadFinished(circleId, landed)
            }
        }
        return inMailbox
    }

    /** Is there a mailbox this circle's events are uploaded to? The same set [uploadEvent] writes to. */
    private fun hasMailbox(circleId: String): Boolean =
        Presign.hasBootstrap(circleId) || relaysFor(circleId).isNotEmpty() ||
            (!relayNodes.containsKey(circleId) && circleFallbackRelays(circleId).isNotEmpty())

    private fun wakeForAuthored(circleId: String, env: ByteArray, banner: PushBanner.Copy?, syncSelf: Boolean,
                                landed: CompletableDeferred<Unit>, media: List<String>) {
        // Push leg (Apple PushManager.wake/syncSelf parity): the blind worker forwards a banner
        // SEALED + SIGNED to each recipient (their NSE decrypts and verifies it really came from
        // us) plus the base64 sealed event inline, so an offline iPhone/Mac member gets a real
        // banner AND ingests the event with no mailbox round-trip. And a silent syncSelf so my own
        // pocketed devices catch up immediately. Android recipients keep polling (no FCM by
        // design) — this leg is for the members who DO hold push tokens.
        scope.launch {
            if (syncSelf) pushSyncSelf(env)
            // Nobody's phone sounds before there is something to open ([AlertHold]).
            if (hasMailbox(circleId)) {
                // Only what this phone can upload: a blob it does not hold will never land.
                val looks = AlertHold.firstLooks(media).filter { any -> any.any { LocalMedia.has(it) } }
                val mine = if (looks.isEmpty()) emptySet() else myRelayIds()
                if (!AlertHold.wait(landed, looks) { videoReadable(it, circleMediaReaders(circleId), mine) })
                    Log.i(TAG, "alert for ${circleId.take(16)} went out before its content was confirmed on a relay")
            }
            val eventB64 = PushPolicy.inline(env)
            val notifJson = banner?.let { bannerJson(it, circleId, mailboxKey(circleId, env)) }
            for (member in runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())) {
                val sealed = notifJson?.let {
                    runCatching { social.sealSignedNotification(member, it) }.getOrNull()
                }
                pushWake(
                    member,
                    ciphertextB64 = sealed?.let { Base64.encodeToString(it, Base64.NO_WRAP) },
                    eventB64 = eventB64,
                    silent = sealed == null,
                )
            }
        }
    }

    private fun broadcastAuthoredNearby(circleId: String, payload: ByteArray) {
        // Nearby mesh (never DMs — they stay point-to-point, matching iOS).
        if (NearbyTransport.active && !circleId.startsWith("dm:")) {
            NearbyTransport.broadcast(Wire.frame(Wire.EVENT, payload))
        }
    }

    // ---- Push relay leg (blind Cloudflare Worker; Apple PushManager parity) ---------------------

    /** The Apple `PushBanner.jsonObject` shape (`{t,b,bp,c,k,e?,p?}`) — sealed per recipient below
     *  so the worker never sees it and the recipient's NSE verifies the signer. `p` = the authored/
     *  PARENT post id, so the recipient's tap opens the exact post (Apple parity). */
    private fun bannerJson(copy: PushBanner.Copy, circleId: String, mailboxKey: String): ByteArray? =
        PushBannerJson.encode(profile.displayName, copy, circleId, mailboxKey = mailboxKey)

    /** Ask the push relay to wake a (possibly offline) peer. [ciphertextB64] = the banner sealed to
     *  THAT peer (worker forwards it blind); null + [silent] = a bannerless content-available wake. */
    private fun pushWake(nodeId: String, ciphertextB64: String?, eventB64: String?, silent: Boolean) {
        if (nodeId.isEmpty()) return
        val body = JSONObject().put("nodeId", nodeId).put("ciphertext", ciphertextB64 ?: "_")
        // The worker drops an event it cannot inline; do not upload what it will throw away.
        if (eventB64 != null && eventB64.length <= PushPolicy.INLINE_MAX_B64) body.put("event", eventB64)
        if (silent) body.put("silent", true)
        pushPost("/notify", body)
    }

    /** Ring a callee that isn't running Haven (Apple PushManager.callPush / FeedStore.pushCallInvite parity): the
     *  caller's name + node id sealed to THEM, sent through the blind worker's `/call` — their PushKit/FCM handler
     *  opens it. Without this an Android→iPhone call only rang an iPhone that happened to be foreground, because
     *  the invite frame itself rides the relay and nothing woke the phone to read it. Best-effort. */
    fun pushCallInvite(nodeId: String, callerName: String, callerHex: String) {
        if (nodeId.isEmpty() || HavenOffline.enabled) return
        scope.launch {
            val json = JSONObject().put("t", callerName).put("h", callerHex).put("ts", System.currentTimeMillis()).toString().toByteArray(Charsets.UTF_8)
            val sealed = runCatching { social.sealSignedNotification(nodeId, json) }.getOrNull()
            if (sealed == null) Log.w(TAG, "pushCallInvite: seal failed for ${nodeId.take(8)} — ringing unnamed")
            pushPost("/call", JSONObject().put("nodeId", nodeId)
                .put("ciphertext", sealed?.let { Base64.encodeToString(it, Base64.NO_WRAP) } ?: "_"))
        }
    }

    /** Multi-device: deliver an envelope to my OWN other devices' push tokens — a silent
     *  content-available push (no self-notify), inline event, no mailbox round-trip. */
    private fun pushSyncSelf(env: ByteArray) {
        // Only an envelope the worker can inline is worth a push: a bigger one would be dropped there anyway
        // ("ev dropped"), and the sibling pulls it from the mailbox on its next poll. A burst is bounded too —
        // a catch-up / re-seal stream used to fire a /notify per envelope, several a second.
        val event = PushPolicy.inline(env) ?: return
        if (!PushPolicy.allowSelfSync()) return
        pushPost("/notify", JSONObject()
            .put("nodeId", accountNodeHex)
            .put("event", event)
            .put("silent", true))
    }

    /** Register this device's FCM token with the push worker under my node id (optional Android wake-up,
     *  [FcmPush]). Signed over `fcm-v1:<token>` so the worker can verify it is mine and a signature made
     *  for APNs or a /flag can't be replayed here. Fire-and-forget: polling stays the fallback. */
    fun registerAndroidPushToken(token: String) {
        flushWebPushRevokes()   // a browser revoked while offline is reported now
        val acct = core.account ?: return
        if (token.isEmpty() || HavenOffline.enabled) return
        val ts = System.currentTimeMillis() / 1000
        val sig = acct.signPushRegistration(FcmPolicy.registrationMaterial(token), ts.toULong())
        pushPost("/register", JSONObject()
            .put("nodeId", accountNodeHex)
            .put("token", token)
            .put("platform", "android")
            .put("ts", ts)
            .put("sig", Base64.encodeToString(sig, Base64.NO_WRAP)))
        FcmPush.noteRegistered(appContext, token)
    }

    /** Ask the push worker to forget an FCM token (`/unregister`, signed by the identity over
     *  `unregister-v1:<token>`). [onSettled] gets true once the worker answered definitively; false (offline,
     *  5xx, no account here) leaves the removal queued by [FcmPush] for the next launch. */
    fun unregisterAndroidPushToken(token: String, onSettled: (Boolean) -> Unit) {
        val acct = core.account
        if (acct == null || token.isEmpty() || HavenOffline.enabled) { onSettled(false); return }
        val ts = System.currentTimeMillis() / 1000
        val sig = acct.signPushRegistration(FcmPolicy.unregisterMaterial(token), ts.toULong())
        val body = JSONObject().put("nodeId", accountNodeHex).put("token", token).put("ts", ts)
            .put("sig", Base64.encodeToString(sig, Base64.NO_WRAP)).toString().toByteArray(Charsets.UTF_8)
        scope.launch { onSettled(postForStatus("/unregister", body)?.let { FcmPolicy.isSettled(it) } ?: false) }
    }

    /** POST `body` to the push worker and return the HTTP status, or null when it could not be reached. */
    private fun postForStatus(path: String, body: ByteArray, timeoutMs: Int = 8000): Int? = runCatching {
        val c = (java.net.URL(pushRelayBase + path).openConnection() as java.net.HttpURLConnection).apply {
            requestMethod = "POST"; doOutput = true; connectTimeout = timeoutMs; readTimeout = timeoutMs
            setRequestProperty("Content-Type", "application/json")
        }
        try { c.outputStream.use { it.write(body) }; c.responseCode } finally { c.disconnect() }
    }.getOrNull()

    /** "Start over": tell the worker to forget this device's token under the identity that is about to be
     *  erased, while its key still exists. Blocking and bounded (the caller runs it off the main thread); not
     *  retried — nothing is left to sign a retry — so a failure falls back to the worker's 120-day expiry. */
    fun unregisterPushForErase(ctx: Context, timeoutMs: Int = 4000) {
        val acct = core.account ?: return
        if (HavenOffline.enabled) return
        val prefs = ctx.applicationContext.getSharedPreferences(FcmPolicy.PREF, Context.MODE_PRIVATE)
        val tokens = (prefs.getStringSet("pendingRemovals", emptySet())!! + listOfNotNull(prefs.getString("token", null))).filter { it.isNotEmpty() }
        for (t in tokens) {
            val ts = System.currentTimeMillis() / 1000
            val sig = acct.signPushRegistration(FcmPolicy.unregisterMaterial(t), ts.toULong())
            val body = JSONObject().put("nodeId", accountNodeHex).put("token", t).put("ts", ts)
                .put("sig", Base64.encodeToString(sig, Base64.NO_WRAP)).toString().toByteArray(Charsets.UTF_8)
            postForStatus("/unregister", body, timeoutMs)
        }
    }

    /** Browsers this account revoked that the push worker has not yet acknowledged (device hex). */
    private fun webRevokes(): MutableSet<String> =
        appContext.getSharedPreferences("haven.push", Context.MODE_PRIVATE).getStringSet("webRevokes", emptySet())!!.toMutableSet()
    private fun saveWebRevokes(v: Set<String>) {
        appContext.getSharedPreferences("haven.push", Context.MODE_PRIVATE).edit().putStringSet("webRevokes", v).apply()
    }

    /** The account revoked a browser: tell the push worker to drop that browser's endpoint and to
     *  refuse its credential from now on (`/unregister-web`, signed by the account). Queued until the
     *  worker answers, so a revocation made offline is delivered on a later launch. */
    fun revokeWebPush(deviceHex: String) {
        saveWebRevokes(webRevokes().apply { add(deviceHex.lowercase()) })
        flushWebPushRevokes()
    }

    /** Send every queued revocation. Called on a revocation and at start. */
    fun flushWebPushRevokes() {
        val acct = core.account ?: return   // no account key here: a linked device cannot revoke
        val pending = webRevokes()
        if (pending.isEmpty() || HavenOffline.enabled) return
        scope.launch {
            for (hex in pending) {
                val ts = System.currentTimeMillis() / 1000
                val sig = acct.signPushRegistration("webpush-revoke-v1:$hex", ts.toULong())
                val body = JSONObject().put("nodeId", accountNodeHex).put("deviceId", hex).put("ts", ts)
                    .put("sig", Base64.encodeToString(sig, Base64.NO_WRAP)).toString().toByteArray(Charsets.UTF_8)
                val ok = runCatching {
                    val c = (java.net.URL("$pushRelayBase/unregister-web").openConnection() as java.net.HttpURLConnection).apply {
                        requestMethod = "POST"; doOutput = true; connectTimeout = 8000; readTimeout = 8000
                        setRequestProperty("Content-Type", "application/json")
                    }
                    try { c.outputStream.use { it.write(body) }; c.responseCode == 200 } finally { c.disconnect() }
                }.getOrDefault(false)
                if (ok) saveWebRevokes(webRevokes().apply { remove(hex) })   // otherwise it stays queued
            }
        }
    }

    /** The push worker's base URL. A seam for the JVM tests, which point it at an in-process server so no
     *  test ever posts to the real worker; production never assigns it. */
    internal var pushRelayBase: String = PUSH_RELAY

    /** Fire-and-forget POST to the push worker ([PUSH_RELAY]) — failures only log (polling is the
     *  fallback lane, exactly as on Apple when push is unconfigured). */
    private fun pushPost(path: String, body: JSONObject) {
        val payload = body.toString().toByteArray(Charsets.UTF_8)
        scope.launch {
            runCatching {
                val c = (java.net.URL(pushRelayBase + path).openConnection() as java.net.HttpURLConnection).apply {
                    requestMethod = "POST"; doOutput = true; connectTimeout = 8000; readTimeout = 8000
                    setRequestProperty("Content-Type", "application/json")
                }
                try {
                    c.outputStream.use { it.write(payload) }
                    val code = c.responseCode
                    if (code != 200) Log.d(TAG, "push $path HTTP $code")
                } finally { c.disconnect() }
            }.onFailure { Log.d(TAG, "push $path failed: ${it.message}") }
        }
    }

    // ---- Nearby offline mesh (opt-in) ----

    private fun nearbyPrefs() = appContext.getSharedPreferences("haven.nearby", Context.MODE_PRIVATE)
    fun enableNearby() { nearbyPrefs().edit().putBoolean("on", true).apply(); NearbyTransport.start(appContext) }
    fun disableNearby() { nearbyPrefs().edit().putBoolean("on", false).apply(); NearbyTransport.stop() }
    fun nearbyActive(): Boolean = NearbyTransport.active
    /** The user's persisted intent — default ON for a P2P app. */
    fun nearbyWanted(): Boolean = nearbyPrefs().getBoolean("on", true)

    /** Honest nearby-mesh state for the sync UI, so the user knows WHY it is / isn't connected. */
    enum class NearbyState { CONNECTED, SEARCHING, NO_PERMISSION, OFF }
    fun nearbyState(): NearbyState = when {
        SyncMetrics.nearbyPeers.intValue > 0 -> NearbyState.CONNECTED
        !nearbyWanted() -> NearbyState.OFF
        !NearbyTransport.hasPermissions(appContext) -> NearbyState.NO_PERMISSION
        else -> NearbyState.SEARCHING
    }
    /** On launch: auto-start Nearby if wanted (default) and the perms are already granted. */
    fun restoreNearbyIfWanted() {
        if (HavenOffline.enabled) return   // haven_no_net: no nearby advertise/discover
        if (nearbyWanted() && NearbyTransport.hasPermissions(appContext)) runCatching { NearbyTransport.start(appContext) }
    }

    /** A nearby peer just connected — greet over the mesh + back-fill the open circle. */
    fun onNearbyConnected() {
        bumpActivity()   // a peer just appeared → sync tight for the catch-up burst
        // Nearby Connections delivers its callbacks on MAIN; everything below seals through the
        // engine (hello, the circle's envelopes, relay announces, the media push) and waits on the
        // engine lock behind any background ingest — the e2e launch sampled main parked here.
        scope.launch { greetNearbyPeer() }
        scope.launch {
            sendHeldPostsNearby()   // whatever is waiting on a relay can go to whoever just arrived
            // Whatever was waiting on a relay may be on that phone: ask again once its posts have
            // arrived. A flapping link re-arms at most every 45s.
            val now = System.currentTimeMillis()
            if (now - lastNearbyRearmMs < 45_000) return@launch
            lastNearbyRearmMs = now
            delay(3_000)
            rearmMissingMedia()
        }
    }

    @Volatile private var lastNearbyRearmMs = 0L

    private fun rearmMissingMedia() {
        synchronized(fastReq) { fastReq.clear() }
        mediaReqAt.clear()
        requestMissingMedia()
    }

    private fun greetNearbyPeer() {
        val hello = helloPayload(DEFAULT_CIRCLE) ?: return
        NearbyTransport.broadcast(Wire.frame(Wire.HELLO, hello))
        val defaultEnvs = runCatching { social.syncEnvelopes(DEFAULT_CIRCLE) }.getOrDefault(emptyList())
        durableKeyState()
        for (env in defaultEnvs) {
            NearbyTransport.broadcast(Wire.frame(Wire.EVENT, Wire.eventPayload(DEFAULT_CIRCLE, env)))
        }
        reannounceOwnRelay()                 // a freshly-connected sibling/friend immediately learns this host's relay
        pushOwnMediaNearby(freshPeer = true) // a newly-connected sibling has nothing — push it my media now
    }

    /**
     * Re-emit the host's OWN relay id (frame 19) to every circle over nearby + to contacts via iroh,
     * WITHOUT the heavy backfill of [adoptRelay]. Frame 19 used to fire only once at relay start, so a
     * sibling/friend that wasn't reachable at that instant never learned the relay (the "sees the Mac
     * nearby but won't show its relay" bug). Cheap (one sealed announce per circle), so it's safe every
     * sync tick + on each connect. iOS reannounceOwnRelay parity.
     */
    private fun reannounceOwnRelay() {
        // My own other devices learn how to REACH the relays I know here too (a linked browser has no
        // other way) — whether or not this device hosts one itself.
        runCatching { teachMyDevicesRelayInterfaces() }
        val hex = runCatching { relayHost?.nodeIdHex() }.getOrNull() ?: return
        if (hex.length != 64) return
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            val sealed = relayAnnounceBlob(c.id, hex) ?: continue
            val frame = Wire.eventPayload(c.id, sealed)  // [LP cid][sealed] — same layout as frame 19
            if (NearbyTransport.active) NearbyTransport.broadcast(Wire.frame(Wire.RELAY_NODE, frame))
            for (idHex in dialTargets(c.id)) {
                sendFrame(Wire.RELAY_NODE, frame, idHex)
            }
        }
    }

    /**
     * Opportunistically PUSH the media I hold to nearby own devices, symmetric-sealed to my account
     * (only my own devices can open it). Rides the nearby mesh — the reliable own-device channel when
     * iroh is blocked — so a linked sibling gets my photos WITHOUT relying on the request/response
     * round-trip (which delivers 0 chunks in practice). Deduplicated (each ref pushed once per peer
     * session) + budgeted + rate-limited (25s/ref); every item is an independent send so one large/slow
     * item can't stall the rest. [freshPeer] re-pushes everything for a newly-connected sibling.
     * All file-read + seal + I/O runs OFF the main thread (the [scope] is Dispatchers.IO). iOS parity.
     */
    private fun pushOwnMediaNearby(freshPeer: Boolean = false) {
        if (!ready || !NearbyTransport.active) return
        // Unsolicited bulk push — the first thing to drop during a call / Battery Saver / heat. The
        // sibling still asks for what it needs (frame 3), which goes through the same gate.
        if (HeavyWorkMonitor.refresh().suspendHeavyIO) return
        val me = runCatching { social.myNodeHex() }.getOrNull() ?: return
        if (freshPeer) pushedNearby.clear()
        val refs = LinkedHashSet<String>()
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            val feed = runCatching { social.feed(c.id, nowMs(), null) }.getOrDefault(emptyList())
            for (item in feed) { refs.addAll(item.media); item.comments.forEach { refs.addAll(it.media) } }
        }
        // A few per pass — paced so the nearby link isn't flooded; the rest follow next tick. Only
        // what the link may carry: on an ultra-constrained link, previews only (see [OwnMediaPush]).
        val picked = OwnMediaPush.pick(refs, pushedNearby, budget = 10,
            eligible = { !LocationShare.isLocation(it) && LocalMedia.has(it) },
            mayMoveOverLink = ::linkMayMove)
        for (ref in picked) {
            if (!shouldServeNearby(ref)) continue
            // Guarded like the request-driven serves: this runs off a TICK, so without it a slow push
            // that hasn't finished by the next pass gets a second copy of itself started on top.
            serveOnce(ref, me) {
                val sf = LocalMedia.openForServing(ref) ?: return@serveOnce
                try { sendMediaChunks(ref, sf.file, me, missing = null, toNearby = false) } finally { sf.release() }
            }
        }
        if (pushedNearby.size > 5000) pushedNearby.clear()
    }

    /**
     * Rate-limit serving a media ref over nearby: a waiting sibling re-requests every cycle, so without
     * this the same blobs were re-served hundreds of times, flooding the serial send queue so NOTHING
     * drained. One serve per ref per 25s lets the queue clear and chunks really deliver. iOS shouldServeNearby.
     */
    private fun shouldServeNearby(ref: String): Boolean {
        val nowMs = System.currentTimeMillis()
        servedAt[ref]?.let { if (nowMs - it < 25_000) return false }
        servedAt[ref] = nowMs
        if (servedAt.size > 4000) servedAt.clear()
        return true
    }

    /**
     * Symmetric key derived from the ACCOUNT seed — both of the user's own devices derive the identical
     * key, so own-device media chunks sealed with it ALWAYS open on the sibling. KEM-sealing-to-self was
     * unreliable (per-device engine identity made decap fail), which is why media between a user's own
     * devices never decrypted. Mirrors the (working) self-sync slot's account-derived key.
     * HKDF-SHA256(ikm=accountSeed, salt="haven-own-media-v1", info=empty, len=32). iOS ownMediaKey parity.
     */
    private val ownMediaKey: javax.crypto.spec.SecretKeySpec? by lazy {
        // Derived from the account SEED, which a seedless device doesn't hold — its own-device media
        // rides the normal circle-media path (device-bundle-sealed) instead. Returns null there.
        if (core.seedless) return@lazy null
        runCatching {
            val seed = core.seed
            val salt = "haven-own-media-v1".toByteArray(Charsets.UTF_8)
            // HKDF-Extract: PRK = HMAC-SHA256(salt, ikm).
            val extractMac = javax.crypto.Mac.getInstance("HmacSHA256")
            extractMac.init(javax.crypto.spec.SecretKeySpec(salt, "HmacSHA256"))
            val prk = extractMac.doFinal(seed)
            // HKDF-Expand: T(1) = HMAC-SHA256(PRK, info | 0x01); 32 bytes = one block, info empty.
            val expandMac = javax.crypto.Mac.getInstance("HmacSHA256")
            expandMac.init(javax.crypto.spec.SecretKeySpec(prk, "HmacSHA256"))
            val okm = expandMac.doFinal(byteArrayOf(0x01))
            javax.crypto.spec.SecretKeySpec(okm.copyOf(32), "AES")
        }.getOrNull()
    }

    /** AES-GCM seal with the own-media key. Output = [12-byte nonce][ciphertext+16-byte tag] (CryptoKit
     *  `.combined` layout, so iOS opens Android chunks and vice-versa). */
    private fun sealOwnMedia(plain: ByteArray): ByteArray? {
        val key = ownMediaKey ?: return null
        return runCatching {
            val nonce = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, key, javax.crypto.spec.GCMParameterSpec(128, nonce))
            nonce + cipher.doFinal(plain)
        }.getOrNull()
    }

    /** AES-GCM open with the own-media key (null if it isn't an own-media chunk → caller falls back to KEM). */
    private fun openOwnMedia(sealed: ByteArray): ByteArray? {
        val key = ownMediaKey ?: return null
        if (sealed.size < 12 + 16) return null
        return runCatching {
            val nonce = sealed.copyOfRange(0, 12)
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.DECRYPT_MODE, key, javax.crypto.spec.GCMParameterSpec(128, nonce))
            cipher.doFinal(sealed, 12, sealed.size - 12)
        }.getOrNull()
    }

    // ---- Circle relay / mailbox (store-and-forward, so posts cross even when not both online) ----

    /**
     * The sealed frame-19 payload for one relay: the legacy bare 64-hex node id, or — when we know the
     * relay's plain-HTTP interface — a JSON `{"node":hex,"urls":[…],"token":…}` so members learn the
     * reliable cross-NAT media path too. Sealed to the circle either way; legacy receivers that expect
     * a bare hex simply ignore the JSON form (wrong length), so mixed versions stay compatible.
     */
    /** The frame-19 announce OBJECT for one relay (`{node, addedAt, urls, token, derp, turn…}`), or
     *  null when there is nothing but the bare id to say. */
    private fun relayAnnounceJson(nodeHex: String): org.json.JSONObject? {
        val e = relayEntries[nodeHex]
        val addedAt = e?.addedAtMs ?: 0L
        val announceUrls = e?.httpUrls?.let { RelayUrls.announcedOnly(it) }.orEmpty()
        val hasHttp = e != null && announceUrls.isNotEmpty() && e.httpToken.isNotEmpty()
        // Always carry the adoption timestamp so receivers can LWW a stale tombstone. Use the JSON form
        // whenever we have EITHER an HTTP interface or a non-zero adoption stamp; a legacy receiver
        // ignores JSON it can't read as a bare hex (wrong length), so mixed versions stay compatible.
        val hasDerp = e != null && e.derpUrl.isNotEmpty()
        val hasTurn = e != null && e.turnUrls.isNotEmpty()
        if (!(hasHttp || addedAt > 0 || hasDerp || hasTurn)) return null
        return org.json.JSONObject().put("node", nodeHex).put("addedAt", addedAt).apply {
            if (hasHttp) { put("urls", JSONArray(announceUrls)); put("token", e.httpToken) }
            if (hasDerp) put("derp", e.derpUrl)
            if (hasTurn) {
                put("turn", JSONArray(e.turnUrls))
                if (e.turnUser.isNotEmpty()) put("turnUser", e.turnUser)
                if (e.turnPass.isNotEmpty()) put("turnPass", e.turnPass)
            }
        }
    }

    private fun relayAnnounceBlob(circleId: String, nodeHex: String): ByteArray? {
        val payload = (relayAnnounceJson(nodeHex)?.toString() ?: nodeHex).toByteArray(Charsets.UTF_8)
        return runCatching { social.sealCircleMedia(circleId, payload) }.getOrNull()
    }

    /**
     * Frame 37 (`RELAY_INTERFACE`, core/haven-client/src/wire.rs): tell my OWN other devices how to
     * reach the relays I know — each relay's HTTP URLs + token and DERP URL — sealed per device and
     * signed by the ACCOUNT key. `[hex64 account][JSON array of frame-19 announce objects]`.
     *
     * A native device learns a relay's interface from the relay itself over the node's blob transport,
     * or from a frame-19 announce once it holds the circle's key. A BROWSER linked to this account has
     * no blob transport and gets the circle's key THROUGH the relay mailbox, so without this it can
     * never take the first step. Receivers accept it only from the account's own key (never a contact,
     * never another linked device), so only a seed-holding device sends it. Cheap — one small sealed
     * frame per sibling — so it rides the sync tick, and goes to a device the moment it is linked
     * ([only]). iOS/desktop parity: `FeedStore.teachMyDevicesRelayInterfaces`,
     * `Engine::teach_my_devices_relay_interfaces`.
     */
    /** When each of my devices was last told how to reach our relays. */
    private val relayTaughtAt = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /**
     * One of MY OWN devices just reached this one: make sure it knows how to reach our relays. The
     * details are otherwise sent once, when a device is linked — exactly when a browser reloads its
     * page — and a browser that missed that frame had a relay it could not use. At most once a minute
     * per device; every other frame costs one map lookup. iOS `teachRelayInterfacesOnContact` parity.
     */
    private fun teachRelayInterfacesOnContact(senderDevice: String) {
        val dev = senderDevice.lowercase()
        val now = System.currentTimeMillis()
        val last = relayTaughtAt[dev]
        if (last != null && now - last < 60_000) return
        if (core.seedless) return
        if (!runCatching { myOtherDeviceHexes() }.getOrDefault(emptyList()).any { it.equals(dev, ignoreCase = true) }) return
        relayTaughtAt[dev] = now
        runCatching { teachMyDevicesRelayInterfaces(only = dev) }
    }

    private fun teachMyDevicesRelayInterfaces(only: String? = null) {
        if (core.seedless) return   // a seedless device holds no account key to sign it with
        val targets = only?.let { listOf(it.lowercase()) } ?: runCatching { myOtherDeviceHexes() }.getOrDefault(emptyList())
        if (targets.isEmpty()) return
        val relays = JSONArray()
        // WHICH circles each relay serves here rides along: the receiver assigns it to exactly those.
        // It used to assign every relay to every circle it had, which carried a private circle onto a
        // friend's relay (e2e `multirelay: no private circle's media on a friend's relay`).
        val served = runCatching { social.circles() }.getOrDefault(emptyList()).associate { it.id to relaysFor(it.id) }
        // Only relays the owner added, each flagged: see [RelayInterfaceFrame].
        for (hex in RelayInterfaceFrame.sendable(relayEntries)) {
            relayAnnounceJson(hex)?.let {
                relays.put(it.put("circles", JSONArray(RelayScope.circlesServed(hex, served)))
                    .put(RelayInterfaceFrame.OWNER_ADDED_KEY, true))
            }
        }
        if (relays.length() == 0) return
        val account = runCatching { social.myNodeHex() }.getOrNull()?.lowercase() ?: return
        val body = account.toByteArray(Charsets.UTF_8) + relays.toString().toByteArray(Charsets.UTF_8)
        for (dev in targets) {
            val sealed = runCatching { social.sealCallFrame(dev, Wire.RELAY_INTERFACE.toUByte(), body) }.getOrNull() ?: continue
            if (sealed.isEmpty()) continue
            runCatching { sendFrame(Wire.RELAY_INTERFACE, sealed, dev) }
        }
    }

    /** Frame 19: [LP circleId][sealCircleMedia(relay node hex | {"node","urls","token"} JSON)].
     *  Store the relay (+ its HTTP interface when announced) + backfill/poll. */
    /** Relay announces that beat the circle's key here — see [RelayAnnounceParking]. */
    private val parkedRelayAnnounces = RelayAnnounceParking()

    /** Re-process parked relay announces (a key may have landed). Cheap when nothing is parked. */
    private fun retryParkedRelayAnnounces() {
        for (p in parkedRelayAnnounces.drain(System.currentTimeMillis())) {
            handleRelayNode(Wire.eventPayload(p.circleId, p.sealed))   // [LP cid][sealed] — frame 19's layout
        }
    }

    private fun handleRelayNode(body: ByteArray) {
        val r = Wire.Reader(body)
        val cidBytes = r.lp() ?: return
        val circleId = String(cidBytes, Charsets.UTF_8)
        val sealed = r.rest()
        if (circleId.isEmpty() || sealed.isEmpty()) return
        val opened = runCatching { social.openCircleMediaSender(circleId, sealed) }.getOrNull() ?: run {
            // Not openable YET (we do not hold this circle's key). Dropping it meant a new device never
            // learned its first relay: park it and retry when keys arrive (hello / event / sync tick).
            parkedRelayAnnounces.park(circleId, sealed, System.currentTimeMillis())
            return
        }
        val announcerHex = opened.senderHex.lowercase()   // authenticated envelope sender (account id)
        val text = String(opened.data, Charsets.UTF_8).trim()
        // Extended announce: JSON {node, urls, token, derp, turn, turnUser, turnPass} — see [RelayAnnounce].
        val ann = RelayAnnounce.parse(text) { relayEntries[it]?.takeIf { e -> e.ownerAdded }?.httpUrls ?: emptyList() } ?: return
        val nodeHex = ann.nodeHex
        val announcedUrls = ann.urls
        val announcedToken = ann.token
        val announcedAddedAt = ann.addedAt
        val announcedDerp = ann.derp
        val announcedTurn = ann.turn
        val announcedTurnUser = ann.turnUser
        val announcedTurnPass = ann.turnPass
        // Announced by a member = we're in; retry what a pending-enrollment relay refused (no-op
        // for any relay not pending).
        triggerPendingEnrollment(listOf(nodeHex), "relay announce")
        // A contact RE-ANNOUNCED a circle relay. Reactivating a deactivated/forgotten entry is allowed
        // ONLY when the announce comes from the relay's OWNER — the announced id is one of the sender's
        // own authorized device ids (their in-app relay; that's what lets your Mac's relay come back on
        // your phone when the Mac itself re-announces it), or their account id (legacy account-id
        // relay). A THIRD-PARTY echo must never resurrect it: every member re-announces every relay
        // they hold proof-of-life for, so a relay the user deliberately deleted — but which is still
        // RUNNING somewhere (an old docker container, a forgotten daemon) — bounced back within one
        // sync tick, forever. Non-owner announces of a tombstoned relay are dropped; brand-new relays
        // still auto-pool below. iOS parity.
        val wasSuppressed = suppressedRelays.contains(nodeHex)
        val wasActive = isRelayActive(nodeHex)
        // (Deleted relays return only on a genuinely NEWER re-add; merely-inactive ones also for their
        // owner — the rules and the reasons live on RelayAnnounce.reactivation.)
        val ownerDevices = if (!wasSuppressed && !wasActive)
            runCatching { social.deviceNodeIdsFor(announcerHex) }.getOrDefault(emptyList()).map { it.lowercase() }
        else emptyList()
        when (RelayAnnounce.reactivation(wasSuppressed, wasActive, announcedAddedAt, relayForgottenAtMs(nodeHex),
            nodeHex, announcerHex, ownerDevices)) {
            RelayAnnounce.Decision.DROP -> return
            RelayAnnounce.Decision.REACTIVATE -> reactivateRelay(nodeHex, adoptedAtMs = announcedAddedAt)
            RelayAnnounce.Decision.KEEP -> {}
        }
        // A contact advertised their circle relay → ADD it to our redundant set for this circle,
        // so members automatically pool relays (more redundancy, no manual setup). Append, never
        // replace — parity with desktop handle_relay_node. Propagate the announced adoption stamp
        // (not now()) so the freshest legit re-add flows without any echo fabricating a new timestamp.
        announcedRelayNodes.add(nodeHex)
        val list = relayNodes.getOrPut(circleId) { RelayNodeMap.newList() }
        ensureRelayEntry(nodeHex, isS3 = false, activate = true, adoptedAtMs = announcedAddedAt)
        // Record the relay's announced HTTP media interface (the reliable cross-NAT path).
        if (announcedUrls.isNotEmpty() && announcedToken.isNotEmpty()) {
            val e = relayEntries[nodeHex]
            // Only a CHANGED interface earns its URLs a skip of the cool-down: members re-announce a
            // relay for 5 min after it dies, and clearing on each one sent us straight back to the
            // dead door (e2e `multirelay` herd check). iOS `RelayAddress.urlsToForgive` parity.
            val forgive = RelayUrls.urlsToForgive(e?.httpUrls, e?.httpToken, announcedUrls, announcedToken)
            val stale = RelayUrls.isStaleRevert(replacedInterfaces[nodeHex], announcedUrls, announcedToken, System.currentTimeMillis())
            if (stale) {
                Log.i(TAG, "relay ${nodeHex.take(8)}: ignoring a stale echo of the http interface it moved off")
            } else if (e != null && (e.httpUrls != announcedUrls || e.httpToken != announcedToken)) {
                if (e.httpUrls.isNotEmpty()) {
                    replacedInterfaces[nodeHex] = RelayUrls.Replaced(e.httpUrls, e.httpToken, System.currentTimeMillis())
                }
                relayEntries[nodeHex] = e.copy(httpUrls = announcedUrls, httpToken = announcedToken)
                saveRelayNodes()
                Log.i(TAG, "learned relay http interface for ${nodeHex.take(8)}: ${announcedUrls.size} url(s)")
            }
            if (!stale) for (u in forgive) httpUrlBad.remove(u)
        }
        // Haven fabric: DERP URL so peers prefer this box over n0 for live NAT.
        if (announcedDerp != null) {
            val e = relayEntries[nodeHex]
            if (e != null && e.derpUrl != announcedDerp) {
                relayEntries[nodeHex] = e.copy(derpUrl = announcedDerp)
                saveRelayNodes()
                refreshHavenFabric()
                Log.i(TAG, "learned relay DERP fabric for ${nodeHex.take(8)}: $announcedDerp")
            }
        }
        if (announcedTurn.isNotEmpty()) {
            val e = relayEntries[nodeHex]
            if (e != null && (e.turnUrls != announcedTurn || e.turnUser != announcedTurnUser || e.turnPass != announcedTurnPass)) {
                relayEntries[nodeHex] = e.copy(
                    turnUrls = announcedTurn,
                    turnUser = announcedTurnUser,
                    turnPass = announcedTurnPass,
                )
                saveRelayNodes()
                refreshHavenFabric()
                Log.i(TAG, "learned relay TURN for ${nodeHex.take(8)}: ${announcedTurn.size} url(s)")
            }
        }
        // A relay is known now: the "Finding a relay…" placeholders retry on the next sweep.
        scope.launch(Dispatchers.Main) { findingRelayMedia.clear() }
        scope.launch(Dispatchers.Main) { bumpRelays() }   // recompose the Relays hub off the inbound thread
        // SUPERSEDE stale account-id relays: under the per-device transport a relay is ALWAYS a device id,
        // never an account id. A relay-list entry equal to a member's (or our own) ACCOUNT id is a dead
        // pre-device-seed leftover — nothing serves it and every media fetch burns a 30s timeout on it (the
        // "2 relays, one is the account id" bug). Learning a real device relay makes them obsolete → drop
        // them so the reachable device relay is what gets dialed. iOS parity; safe under the 154 cutover.
        val staleAccounts = (runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList()) +
                             listOf(runCatching { social.myNodeHex() }.getOrDefault(""))).map { it.lowercase() }.toSet()
        var supersededAny = false
        val superseded = RelayNodeMap.supersededAccountRelays(RelayNodeMap.copy(list), nodeHex, staleAccounts) { a ->
            // Live evidence it's a real relay: it was itself announced as a relay, or announced an
            // HTTP interface. A dead pre-device-seed leftover never is.
            a in announcedRelayNodes || relayEntries[a]?.httpUrls?.isNotEmpty() == true
        }
        for (a in superseded) if (list.remove(a)) { suppressedRelays.add(a); supersededAny = true }
        if (supersededAny) saveRelayNodes()
        if (list.contains(nodeHex)) { saveRelayNodes(); return }
        list.add(nodeHex)
        saveRelayNodes()
        Log.i(TAG, "learned relay for $circleId: ${nodeHex.take(8)}")
        scope.launch {
            backfillMailbox(circleId)   // upload everything I've already posted here
            pollMailbox()
        }
    }

    // ---- Relay interface self-heal (rotated/never-learned HTTP front doors) ----------------------

    /** Per relay: the HTTP interface we last moved OFF, so a stale frame-19 echo of it is not
     *  re-adopted ([RelayUrls.isStaleRevert]). In memory only — a restart re-learns from scratch. */
    private val replacedInterfaces = java.util.concurrent.ConcurrentHashMap<String, RelayUrls.Replaced>()

    /** Last self-heal fetch attempt per relay (unix ms), so a media-miss storm can't hammer the
     *  same relay. Mirrors iOS `relayInterfaceRefreshMs`. */
    private val relayInterfaceRefreshMs = HashMap<String, Long>()

    /**
     * Fetch a relay's SELF-PUBLISHED interface (`haven/relay/__interface__` — its current public
     * HTTP URLs + token + DERP/TURN, written by the relay process at startup) over the iroh
     * channel that still works, and adopt it exactly like a frame-19 announce. This is the
     * self-heal for the failure that stranded media while posts flowed: a CLI relay restart
     * rotates its free-tunnel URL, every client keeps polling the mailbox over iroh (fine) and
     * fetching media over a front door that no longer exists (dead) — and the paste-wire flow
     * only ever ran once at adopt time. After adopting we re-announce, so members with no iroh
     * reach — including builds older than this one — learn the URL from the mailbox. iOS
     * `refreshRelayInterfaceIfNeeded` parity.
     */
    private fun refreshRelayInterfaceIfNeeded(nodeHex: String, force: Boolean = false) {
        val lower = nodeHex.trim().lowercase()
        if (lower.length != 64) return   // s3: pseudo-relays have no iroh side to ask
        // Only when we hold no HTTP interface, or every URL we hold is unusable from here
        // (bad window / LAN-implausible — httpUrlsFor is the one "usable" judge) — OR when a caller
        // has just WATCHED the front door fail (`force`).
        //
        // Holding a URL is not evidence it works, and this guard used to treat it as if it were.
        // A rotated free-tunnel hostname stays a well-formed public https URL forever, so
        // `httpUrlsFor` keeps calling it usable; meanwhile neither failure mode marks it bad — a
        // 404 is read as "the relay lacks this blob" and a 403 as "the relay is healthy, we're not
        // authorized". Nothing could ever make the held set empty, so the one mechanism that can
        // learn the new hostname over iroh was permanently unreachable. The relay self-heals on
        // restart exactly as designed; the client just refused to ask. The 5-minute throttle below
        // is what keeps `force` cheap.
        val held = relayEntries[lower]
        if (!force && held != null && httpUrlsFor(held).isNotEmpty()) return
        val nowMs = System.currentTimeMillis()
        // A caller that WATCHED the front door fail (`force`: a 401 on a rotated token) may ask once a
        // minute; the speculative path keeps the 5-minute gap. iOS parity.
        val minGap = if (force) 60_000L else 300_000L
        synchronized(relayInterfaceRefreshMs) {
            if (nowMs - (relayInterfaceRefreshMs[lower] ?: 0L) < minGap) return
            relayInterfaceRefreshMs[lower] = nowMs
        }
        scope.launch {
            val client = relayClientFor(lower) ?: return@launch
            val data = runCatching { client.get("haven/relay/__interface__") }.getOrNull() ?: return@launch
            val o = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return@launch
            // A relay may only describe ITSELF — the key is served from its own store, but
            // never adopt a doc whose node field disagrees with who we asked.
            if (o.optString("node", "").trim().lowercase() != lower) return@launch
            // The document is REMOTE data: a relay a circle announcement introduced can name anything.
            // Urls, derp and turn all go through core's shared predicate, judged by who added the relay.
            val ownerAdded = relayEntries[lower]?.ownerAdded == true
            val urls = RelayUrls.interfaceUrls(
                o.optJSONArray("urls")?.let { a -> (0 until a.length()).map { i -> a.optString(i) } } ?: emptyList(), ownerAdded)
            val token = o.optString("token", "")
            if (urls.isEmpty() || token.isEmpty()) return@launch
            Log.i(TAG, "relay interface ${lower.take(10)}: learned ${urls.size} url(s) over iroh — adopting + re-announcing")
            ensureRelayEntry(lower, isS3 = false, activate = true)
            relayEntries[lower]?.let { held ->
                // The relay's OWN doc is authoritative: it lifts any stale-echo guard, and the door it
                // replaces becomes the one an echo must not bring back.
                if (held.httpUrls.isNotEmpty() && (held.httpUrls != urls || held.httpToken != token)) {
                    replacedInterfaces[lower] = RelayUrls.Replaced(held.httpUrls, held.httpToken, System.currentTimeMillis())
                } else if (held.httpUrls == urls && held.httpToken == token) {
                    replacedInterfaces.remove(lower)
                }
                relayEntries[lower] = held.copy(httpUrls = urls, httpToken = token)
            }
            // Rotated hostname — stop skipping the old cool-down window.
            for (u in urls) httpUrlBad.remove(u)
            val derp = RelayUrls.interfaceDerp(o.optString("derp", ""), ownerAdded) ?: ""
            if (derp.isNotEmpty()) {
                relayEntries[lower]?.let { relayEntries[lower] = it.copy(derpUrl = derp) }
            }
            val turn = RelayUrls.interfaceTurn(
                o.optJSONArray("turn")?.let { a -> (0 until a.length()).map { i -> a.optString(i) } } ?: emptyList(), ownerAdded)
            if (turn.isNotEmpty()) {
                // Same credential defaults as the frame-19/paste parsers of this JSON shape.
                val turnUser = o.optString("turnUser", "").ifEmpty { "haven" }
                val turnPass = o.optString("turnPass", "").ifEmpty { token }
                relayEntries[lower]?.let {
                    relayEntries[lower] = it.copy(turnUrls = turn, turnUser = turnUser, turnPass = turnPass)
                }
            }
            saveRelayNodes()
            if (derp.startsWith("http") || turn.isNotEmpty()) refreshHavenFabric()
            withContext(Dispatchers.Main) { bumpRelays() }
            // React like a frame-19 that taught us a public URL: pull what we were missing and
            // push what the circle was missing, then re-announce so everyone else learns it too.
            val circles = relayNodes.toMap().filterValues { it.contains(lower) }.keys
            for (cid in circles) {
                // Sealed frame-19 with the freshly-learned interface — members with no iroh reach
                // to this relay learn the rotated URL from us (nearby + direct; the sync tick's
                // proven-alive re-announce keeps propagating it from here on).
                val sealed = relayAnnounceBlob(cid, lower)
                if (sealed != null) {
                    val frame = Wire.eventPayload(cid, sealed)  // [LP cid][sealed] — same layout as frame 19
                    if (NearbyTransport.active) NearbyTransport.broadcast(Wire.frame(Wire.RELAY_NODE, frame))
                    for (idHex in dialTargets(cid)) sendFrame(Wire.RELAY_NODE, frame, idHex)
                }
                backfillMailbox(cid)
                backfillHistoryToRelay(cid)
            }
            reannounceOwnRelay()
            pollMailbox()
        }
    }

    /** The account (or this device's own key) whose node id is [me]: the one allowed to sign a hairpin join. */
    fun hairpinSigner(me: String): uniffi.haven_ffi.Account? {
        val candidates = listOfNotNull(core.account, runCatching { DeviceKeyStore.deviceAccount() }.getOrNull())
        return candidates.firstOrNull { runCatching { it.nodeIdHex() }.getOrNull().equals(me, ignoreCase = true) }
    }

    /** Active relays offering TURN whose credentials are expiring, expired or not the time-limited shape. */
    private fun relaysNeedingTurnRefresh(): List<String> {
        val now = TurnCredentialPolicy.nowSecs()
        return relayEntries.entries.filter { (hex, e) ->
            e.active && hex.length == 64 && e.turnUrls.isNotEmpty() && TurnCredentialPolicy.needsRefresh(e.turnUser, now)
        }.map { it.key.lowercase() }
    }

    fun turnCredentialsNeedRefresh(): Boolean = relaysNeedingTurnRefresh().isNotEmpty()

    /**
     * Before a call: re-read each such relay's own interface (`haven/relay/__interface__`) for fresh
     * `turnUser` / `turnPass`, bounded by [timeoutMs]. Only the TURN pair is adopted here. On failure the
     * call goes ahead without TURN (STUN-only). Apple parity (FeedStore.refreshTurnCredentials).
     */
    suspend fun refreshTurnCredentials(timeoutMs: Long = 3_000) {
        val targets = relaysNeedingTurnRefresh()
        if (targets.isEmpty()) return
        kotlinx.coroutines.withTimeoutOrNull(timeoutMs) {
            kotlinx.coroutines.coroutineScope {
                targets.forEach { hex -> launch { runCatching { fetchTurnCredentials(hex) } } }
            }
        }
    }

    private suspend fun fetchTurnCredentials(lower: String) {
        val client = relayClientFor(lower) ?: return
        val data = runCatching { client.get("haven/relay/__interface__") }.getOrNull() ?: return
        val o = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return
        if (o.optString("node", "").trim().lowercase() != lower) return
        val user = o.optString("turnUser", "")
        val pass = o.optString("turnPass", "")
        if (user.isEmpty() || pass.isEmpty() || !TurnCredentialPolicy.mayUse(user, TurnCredentialPolicy.nowSecs())) return
        val held = relayEntries[lower] ?: return
        val published = RelayUrls.interfaceTurn(
            o.optJSONArray("turn")?.let { a -> (0 until a.length()).map { i -> a.optString(i) } } ?: emptyList(), held.ownerAdded)
        val urls = published.ifEmpty { held.turnUrls }
        if (urls.isEmpty()) return
        relayEntries[lower] = held.copy(turnUrls = urls, turnUser = user, turnPass = pass)
        saveRelayNodes()
        refreshHavenFabric()
    }

    /** Frame 20: [LP circleId][sealCircleMedia(bootstrap GET URL)] for the S3 pre-signed pool. */
    private fun handlePresignBootstrap(body: ByteArray) {
        val r = Wire.Reader(body)
        val cidBytes = r.lp() ?: return
        val circleId = String(cidBytes, Charsets.UTF_8)
        val sealed = r.rest()
        if (circleId.isEmpty() || sealed.isEmpty()) return
        val open = runCatching { social.openCircleMedia(circleId, sealed) }.getOrNull() ?: return
        val url = String(open, Charsets.UTF_8).trim()
        if (!url.startsWith("http")) return
        Presign.setBootstrap(circleId, url)
        Log.i(TAG, "adopted S3 presign pool for $circleId")
        scope.launch { backfillMailbox(circleId); pollMailbox() }
    }

    /**
     * Adopt a relay node for all circles (Settings paste) — ADDED to the redundant set, not
     * replacing existing relays — + tell contacts via frame 19. Adopt several for redundancy.
     * This is the EXPLICIT path, so it CLEARS any suppression AND reactivates the entry.
     */
    /** This circle's relay LINK — hand it to a `haven-relay` daemon / the Docker relay
     *  (`haven-relay run --link <link>`); it then prints a node id you paste back via adoptRelay.
     *  Carries only the circle tag + public member node ids (no key material). Parity with iOS. */
    fun relayLink(circleId: String = activeCircle.value): String? = runCatching {
        val members = social.contactNodeIds(circleId).toMutableList()
        runCatching { social.myNodeHex() }.getOrNull()?.let { members.add(it) }
        uniffi.haven_ffi.makeRelayLink(circleId, members)
    }.getOrNull()

    /**
     * Adopt a relay. Accepts either a bare 64-hex node id, or the JSON interface blob printed by
     * `haven-relay` (`{"node","urls","token","derp","turn",…}`) so HTTP media + DERP + TURN are
     * learned in one paste and re-announced to the circle (frame 19).
     */
    fun adoptRelay(nodeHex: String, name: String? = null, setDefault: Boolean = false) {
        val raw = nodeHex.trim()
        var hex = raw.lowercase()
        var urls: List<String> = emptyList()
        var token = ""
        var derp = ""
        var turnUrls: List<String> = emptyList()
        var turnUser = ""
        var turnPass = ""
        if (raw.startsWith("{")) {
            val o = runCatching { JSONObject(raw) }.getOrNull() ?: return
            hex = o.optString("node", "").trim().lowercase()
            urls = o.optJSONArray("urls")?.let { a ->
                (0 until a.length()).mapNotNull { i -> a.optString(i).takeIf { u -> u.startsWith("http") } }
            } ?: emptyList()
            token = o.optString("token", "")
            derp = o.optString("derp", "").trim().trimEnd('/')
            turnUrls = o.optJSONArray("turn")?.let { a ->
                (0 until a.length()).mapNotNull { i ->
                    a.optString(i).takeIf { u -> u.startsWith("turn:") || u.startsWith("turns:") }
                }
            } ?: emptyList()
            turnUser = o.optString("turnUser", "")
            turnPass = o.optString("turnPass", "")
            if (turnUser.isEmpty() && turnUrls.isNotEmpty()) turnUser = "haven"
            if (turnPass.isEmpty() && turnUrls.isNotEmpty() && token.isNotEmpty()) turnPass = token
        }
        if (hex.length != 64) return
        unforgetRelay(hex)   // explicit adoption overrides a prior Forget + records a re-add CLEAR for self-sync
        ensureRelayEntry(hex, name = name, isS3 = false, activate = true)   // adoptedAtMs=0 → stamp now()
        relayEntries[hex]?.let { relayEntries[hex] = it.copy(ownerAdded = true, ownerTrustUnsure = false) }   // typed / scanned by the owner
        if (urls.isNotEmpty() && token.isNotEmpty()) {
            val e = relayEntries[hex]
            if (e != null) relayEntries[hex] = e.copy(httpUrls = urls, httpToken = token)
        }
        if (derp.isNotEmpty()) {
            val e = relayEntries[hex]
            if (e != null) relayEntries[hex] = e.copy(derpUrl = derp)
        }
        if (turnUrls.isNotEmpty()) {
            val e = relayEntries[hex]
            if (e != null) relayEntries[hex] = e.copy(turnUrls = turnUrls, turnUser = turnUser, turnPass = turnPass)
        }
        if (derp.isNotEmpty() || turnUrls.isNotEmpty()) {
            refreshHavenFabric()
        }
        if (setDefault) defaultRelayHex = hex
        scope.launch {
            // runCatching: an uncaught throw here would take the whole process down, not just this adopt.
            for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
                val cid = c.id
                val list = relayNodes.getOrPut(cid) { RelayNodeMap.newList() }
                if (!list.contains(hex)) list.add(hex)
                // Tell members (sealed) so they use the same mailbox + fabric.
                val sealed = relayAnnounceBlob(cid, hex)
                if (sealed != null) {
                    val frame = Wire.eventPayload(cid, sealed)  // [LP cid][sealed] — same layout as frame 19
                    for (idHex in dialTargets(cid)) sendFrame(Wire.RELAY_NODE, frame, idHex)
                }
                backfillMailbox(cid)
            }
            saveRelayNodes()
            // A circle's relays ride self-sync, and frame 19 above only reaches the circle's OTHER
            // members — my own devices otherwise waited out the periodic pass (minutes) before they
            // could read a circle that now lives only on this relay (e2e multirelay, 2026-10-06).
            selfSyncNudge()   // the relay change reaches my other devices in seconds, not the next periodic pass
            withContext(Dispatchers.Main) { bumpRelays() }
            pollMailbox()
        }
    }

    /**
     * Add an S3 bucket as a (store-and-forward) relay: persist its creds via [StorageStore], record a
     * RelayEntry(isS3=true) so it shows in the Relays list, and associate it with every circle. The
     * secret lives in StorageStore (the device-local creds store), never in the relays prefs. Mirrors
     * iOS `addS3Relay` — represented as a synthetic "s3:<bucket>" relay id.
     */
    fun addS3Relay(config: StorageStore.Config, name: String?, setDefault: Boolean) {
        if (!config.isConfigured) return
        StorageStore.save(appContext, config)
        val hex = "s3:${config.bucket.trim()}"
        unforgetRelay(hex)   // explicit re-add overrides a prior Forget + records a self-sync CLEAR
        ensureRelayEntry(hex, name = name, isS3 = true, activate = true)
        if (setDefault) defaultRelayHex = hex
        scope.launch {
            for (c in social.circles()) {
                val list = relayNodes.getOrPut(c.id) { RelayNodeMap.newList() }
                if (!list.contains(hex)) list.add(hex)
                backfillMailbox(c.id)
            }
            saveRelayNodes()
            selfSyncNudge()   // the relay change reaches my other devices in seconds, not the next periodic pass
            withContext(Dispatchers.Main) { bumpRelays() }
            pollMailbox()
        }
    }

    /**
     * DEACTIVATE a relay across EVERY circle (non-destructive): flip active=false, KEEP its name +
     * circle associations, suppress passive auto-relearn while inactive, and drop its cached
     * connection + health. The config survives so it can be reactivated later. Mirrors iOS `forget`.
     */
    fun forgetRelay(nodeHex: String) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        scope.launch {
            val e = relayEntries[hex]
            relayEntries[hex] = if (e != null) e.copy(active = false)
                else RelayEntry(hex, shortRelayName(hex), false, relayNow(), hex.startsWith("s3:"))
            // Keep relayNodes + the default intact — only the active flag changes. relaysFor() already
            // filters inactive entries out, so it stops being dialed/served immediately.
            suppressedRelays.add(hex)   // tombstone so passive auto-learn can't resurrect it
            forgotAtRelays[hex] = relayNow()   // LWW: a re-announce only wins if (re-)added AFTER this
            clearedRelayForgets.remove(hex)   // a fresh deletion supersedes any prior re-add clear
            saveRelayNodes()
            relayMutex(hex).withLock {
                runCatching { relayClients.remove(hex)?.close() }
                relayHealth.remove(hex)
            }
            invalidateListDigests(hex)   // its cached LIST digests describe a relay we no longer read
            selfSyncNudge()   // the relay change reaches my other devices in seconds, not the next periodic pass
            withContext(Dispatchers.Main) { bumpRelays() }
        }
    }

    /** Reactivate a deactivated relay: flip active=true + clear its suppression so it's dialed again.
     *  `adoptedAtMs`: 0 = explicit local reactivation (stamp now()); non-zero = the announce's stamp. */
    fun reactivateRelay(nodeHex: String, adoptedAtMs: Long = 0) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        unforgetRelay(hex)   // clears suppression/forget + records a re-add CLEAR so self-sync supersedes a stale sibling tombstone
        ensureRelayEntry(hex, activate = true, adoptedAtMs = adoptedAtMs)
        relayHealth.remove(hex)   // clear stale backoff so it's retried immediately
        saveRelayNodes()
        if (adoptedAtMs == 0L) selfSyncNudge()   // a local reactivation, not a learned re-announce: tell my devices now
        bumpRelays()
    }

    /** Clear a relay's FORGOTTEN tombstone (an explicit adoption / reactivation overrides a prior Forget)
     *  and — when it WAS forgotten — record the re-add as a CLEAR (hex → now) so self-sync supersedes a
     *  sibling's stale deletion tombstone instead of the grow-only tombstone re-forgetting it forever.
     *  Mirrors iOS `unforget`. Caller persists via saveRelayNodes(). */
    private fun unforgetRelay(hex: String) {
        val hadTombstone = suppressedRelays.remove(hex)
        val hadForget = forgotAtRelays.remove(hex) != null
        if (hadTombstone || hadForget) clearedRelayForgets[hex] = relayNow()
    }

    /** ERASE a relay for good — its associations across every circle, its entry, the default, caches. */
    fun eraseRelayNow(nodeHex: String) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        scope.launch {
            val servedCircles = relayNodes.filterValues { it.contains(hex) }.keys.toList()
            for (list in relayNodes.values) RelayNodeMap.removeRelay(list, hex)
            relayNodes.entries.removeAll { it.value.isEmpty() }
            // Archive BEFORE the entry and its associations are gone — afterwards there is nothing
            // left to reconstruct it from. Note relayNodes was already swept above, so the circle list
            // is captured from the pre-sweep snapshot taken at the top of this block.
            relayEntries[hex]?.let { e ->
                erasedRelays[hex] = ErasedRelay(e, servedCircles, defaultRelayHex == hex, relayNow())
                pruneErasedRelays()
            }
            if (defaultRelayHex == hex) defaultRelayHex = ""
            relayEntries.remove(hex)
            suppressedRelays.add(hex)
            forgotAtRelays[hex] = relayNow()   // LWW deletion stamp (a later re-add can still supersede)
            clearedRelayForgets.remove(hex)   // a fresh deletion supersedes any prior re-add clear
            forgetBackedUp(hex)   // relay gone for good → re-mirror if a relay with this id ever returns
            saveRelayNodes()
            relayMutex(hex).withLock {
                runCatching { relayClients.remove(hex)?.close() }
                relayHealth.remove(hex)
            }
            withContext(Dispatchers.Main) { bumpRelays() }
        }
    }

    /** Rename a relay (user-facing label only). */
    fun renameRelay(nodeHex: String, name: String) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        val trimmed = name.trim()
        val e = relayEntries[hex] ?: return
        if (trimmed.isEmpty()) return
        relayEntries[hex] = e.copy(name = trimmed)
        saveRelayNodes(); bumpRelays()
    }

    /** Pick a relay as the all-circles default (or null to clear it). */
    fun setDefaultRelay(nodeHex: String?) {
        val hex = nodeHex?.let { if (it.startsWith("s3:")) it else it.trim().lowercase() }
        if (hex != null) ensureRelayEntry(hex, activate = true)
        defaultRelayHex = hex ?: ""
        saveRelayNodes(); bumpRelays()
        selfSyncNudge()   // the relay change reaches my other devices in seconds, not the next periodic pass
    }

    /** Toggle whether a single configured relay applies to one circle (per-circle override). */
    fun setCircleRelay(circleId: String, nodeHex: String, on: Boolean) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        if (on) {
            val list = relayNodes.getOrPut(circleId) { RelayNodeMap.newList() }
            if (!list.contains(hex)) list.add(hex)
        } else {
            relayNodes[circleId]?.let { RelayNodeMap.removeRelay(it, hex) }
            if (relayNodes[circleId]?.isEmpty() == true) relayNodes.remove(circleId)
        }
        saveRelayNodes(); bumpRelays()
        selfSyncNudge()   // the relay change reaches my other devices in seconds, not the next periodic pass
        scope.launch { if (on) backfillMailbox(circleId); pollMailbox() }
    }

    /** The relays EXPLICITLY associated with this circle (no default fallback, INCLUDING inactive). */
    fun explicitRelaysForCircle(circleId: String): List<String> = relayNodes[circleId]?.let { RelayNodeMap.copy(it) } ?: emptyList()

    // ---- RelayEntry bookkeeping (deactivate-not-erase model) ----

    /** Epoch-ms as a Long for relay bookkeeping (the top-level nowMs() returns ULong for the FFI). */
    private fun relayNow() = System.currentTimeMillis()

    private fun shortRelayName(hex: String): String = RelayEntryCodec.shortName(hex)

    /** True when a relay is recorded + currently active. Unknown hexes are treated active (nothing breaks). */
    fun isRelayActive(hex: String): Boolean = relayEntries[hex]?.active ?: true

    /** Create-or-update a RelayEntry. `activate` flips it on; lastSeen is stamped now on first create.
     *  `adoptedAtMs`: 0 = explicit local adoption (stamp now()); non-zero = the announce's adoption
     *  stamp (propagate it, don't invent a fresh one — inventing now() on every echo would let a stale
     *  relay's re-announce keep beating a user's forget = the zombie loop). Adoption stamp only moves
     *  FORWARD (max). Mirrors iOS `ensureEntry(adoptedAtMs:)`. */
    private fun ensureRelayEntry(hex: String, name: String? = null, isS3: Boolean = false, activate: Boolean = false, adoptedAtMs: Long = 0) {
        val e = relayEntries[hex]
        relayEntries[hex] = if (e != null) {
            e.copy(
                name = if (!name.isNullOrBlank()) name else e.name,
                active = if (activate) true else e.active,
                addedAtMs = if (adoptedAtMs > 0) maxOf(e.addedAtMs, adoptedAtMs) else e.addedAtMs,
            )
        } else {
            RelayEntry(hex, if (name.isNullOrBlank()) shortRelayName(hex) else name, true, relayNow(), isS3,
                addedAtMs = if (adoptedAtMs > 0) adoptedAtMs else relayNow())
        }
        saveRelayNodes()
    }

    /** Stamp a relay as just-seen (a successful op) — persisted so "last seen" survives a restart. */
    private fun markRelaySeen(hex: String) {
        val e = relayEntries[hex] ?: return
        val now = relayNow()
        // Throttled: this runs on every relay op (2s live polls, call-frame PUTs); re-saving the
        // relay table each time was an fsync storm that froze main via QueuedWork (RelaySeenStamp).
        if (!RelaySeenStamp.shouldRestamp(e.lastSeenMs, now)) return
        relayEntries[hex] = e.copy(lastSeenMs = now)
        saveRelayNodes()   // stamp-only change → coalesced to ≤1 table write a minute
    }

    private val relaySeenSaves = WriteCoalescer(RelaySeenStamp.MIN_INTERVAL_MS)
    private val relaySaveLock = Any()
    /** The relay table as last WRITTEN, minus last-seen stamps (see [saveRelayNodes]). */
    private var lastRelayShape: String? = null
    private var lastRelayEntryShapes: Map<String, RelayEntry> = emptyMap()

    /** Ensure every relay referenced by relayNodes / the default has a RelayEntry (legacy migration). */
    private fun migrateRelayEntries() {
        var changed = false
        val known = HashSet<String>()
        for (list in relayNodes.values) known.addAll(list)
        if (defaultRelayHex.isNotEmpty()) known.add(defaultRelayHex)
        for (hex in known) if (relayEntries[hex] == null) {
            relayEntries[hex] = RelayEntry(hex, shortRelayName(hex), true, relayNow(), hex.startsWith("s3:"))
            changed = true
        }
        if (changed) saveRelayNodes()
    }

    /**
     * Relays stored with a plain-http address for a PUBLIC host move to https when that host answers
     * https; the http form is dropped, the relay entry stays. An address that does not answer is left
     * as it was, so no relay is lost. Private and loopback addresses are never touched (a relay the
     * user added on their own network stays http). Runs off the main thread, once per launch.
     */
    private fun upgradeRelayUrlsToHttps() {
        val pending = relayEntries.values.filter { e -> e.httpUrls.any { RelayUrls.httpsCandidates(it).isNotEmpty() } }
        if (pending.isEmpty()) return
        scope.launch(Dispatchers.IO) {
            val client = okhttp3.OkHttpClient.Builder()
                .connectTimeout(5, java.util.concurrent.TimeUnit.SECONDS).readTimeout(5, java.util.concurrent.TimeUnit.SECONDS)
                .followRedirects(false).followSslRedirects(false).build()
            val answers = { url: String ->
                runCatching { client.newCall(okhttp3.Request.Builder().url(url).head().build()).execute().use { true } }.getOrDefault(false)
            }
            for (e in pending) {
                val now = relayEntries[e.hex] ?: continue
                val next = RelayUrls.upgraded(now.httpUrls, answers)
                if (next == now.httpUrls) continue
                relayEntries[e.hex] = (relayEntries[e.hex] ?: continue).copy(httpUrls = next)
                for (u in next) httpUrlBad.remove(u)
                saveRelayNodes()
                Log.i(TAG, "relay ${e.hex.take(8)}: http address upgraded to https")
            }
        }
    }

    /** ERASE only entries that are BOTH inactive AND unseen > 7 days. Called on launch + the sync timer. */
    fun purgeStaleRelays() {
        val cutoff = relayNow()
        val dead = relayEntries.values.filter { !it.active && (cutoff - it.lastSeenMs) > RELAY_STALE_AFTER_MS }
        for (e in dead) eraseRelayNow(e.hex)
    }

    /** Every configured relay (active + inactive), active-first then by name — for the Relays hub. */
    fun allRelayEntries(): List<RelayEntry> = relayEntries.values.toList().sortedWith(
        // Snapshot to a list BEFORE sorting: sorting a live map view lets entries move underneath the
        // comparator, and a comparator that sees an inconsistent set is how TimSort throws.
        compareByDescending<RelayEntry> { it.active }.thenBy { it.name.lowercase() }
    )

    // ---- Deleted-relay archive (undo for "Delete now") -----------------------------------
    //
    // eraseRelayNow drops the entry, every circle association and the default pick, and a relay is a
    // 64-character node id — not something anyone re-adds from memory. Archive enough to put it back.
    // Apple parity (RelayMailboxStore.erasedRelays / restoreErased).

    data class ErasedRelay(val entry: RelayEntry, val circles: List<String>, val wasDefault: Boolean, val erasedAt: Long)

    private val erasedRelays = SharedCollections.map<ErasedRelay>()
    private const val ERASED_KEEP_MAX = 12
    private const val ERASED_TTL_MS = 30L * 24 * 60 * 60 * 1000

    /** Deleted relays that can still be brought back, newest deletion first. */
    fun erasedRelayList(): List<ErasedRelay> {
        val cutoff = relayNow() - ERASED_TTL_MS
        return erasedRelays.values.filter { it.erasedAt > cutoff }.sortedByDescending { it.erasedAt }
    }

    /** Undo a "Delete now": put the entry, its circle associations and (if it held it) the default
     *  back, clearing the suppression + deletion stamps so the next self-sync pass cannot read our own
     *  tombstone and delete it again. */
    fun restoreErasedRelay(nodeHex: String) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        val rec = erasedRelays.remove(hex) ?: return
        scope.launch {
            val now = relayNow()
            relayEntries[hex] = rec.entry.copy(active = true, lastSeenMs = now, addedAtMs = now)
            for (cid in rec.circles) {
                val list = relayNodes.getOrPut(cid) { RelayNodeMap.newList() }
                if (!list.contains(hex)) list.add(hex)
            }
            if (rec.wasDefault && defaultRelayHex.isEmpty()) defaultRelayHex = hex
            suppressedRelays.remove(hex)
            forgotAtRelays.remove(hex)
            clearedRelayForgets[hex] = now   // publish an explicit CLEAR so a sibling's tombstone loses
            forgetBackedUp(hex)              // its copy of our media may be stale or gone — re-mirror
            relayMutex(hex).withLock { relayHealth.remove(hex) }
            saveRelayNodes()
            withContext(Dispatchers.Main) { bumpRelays() }
        }
    }

    /** Forget an archived deletion for good (the user chose not to keep the undo around). */
    fun dropErasedRelay(nodeHex: String) {
        if (erasedRelays.remove(nodeHex) == null) return
        saveRelayNodes(); bumpRelays()
    }

    private fun pruneErasedRelays() {
        val cutoff = relayNow() - ERASED_TTL_MS
        erasedRelays.entries.removeIf { it.value.erasedAt <= cutoff }
        while (erasedRelays.size > ERASED_KEEP_MAX) {
            val oldest = erasedRelays.values.minByOrNull { it.erasedAt } ?: break
            erasedRelays.remove(oldest.entry.hex)
        }
    }

    /** The all-circles default relay hex, or null. */
    fun defaultRelay(): String? = defaultRelayHex.ifEmpty { null }

    /** Bump so the relay-settings UI recomposes after the adopted set / health changes. */
    var relaysVersion = mutableStateOf(0); private set
    private fun bumpRelays() { relaysVersion.value++ }

    /** The redundant ACTIVE relay set for a circle: its own list plus the all-circles default (deduped).
     *  Deactivated relays are filtered out so they aren't dialed/served, but their config survives. */
    private fun relaysFor(circleId: String): List<String> {
        // `relayStoodDown` matters far more here than in [allRelays]: this is the hot path (mailbox
        // list/put, selfsync, hello, live-call, media fetch). Gating only [allRelays] meant the
        // stand-down was computed, logged, and then ignored by nearly every request that mattered.
        val out = (relayNodes[circleId] ?: emptyList())
            .filter { isRelayActive(it) && !relayStoodDown(it) }.toMutableList()
        if (defaultRelayHex.isNotEmpty() && isRelayActive(defaultRelayHex) &&
            !relayStoodDown(defaultRelayHex) && !out.contains(defaultRelayHex) &&
            circleInheritsRelay(circleId, defaultRelayHex))
            out.add(defaultRelayHex)
        return out
    }

    private val relayScope = RelayScope()

    /** May [circleId] take [relayHex] WITHOUT the user having ticked it for that circle — i.e. as the
     *  all-circles default or as a guess for a circle with no relays yet? Not when it is a friend's relay
     *  and that friend is not in the circle ([RelayScope]). Explicit per-circle assignments never ask. */
    internal fun circleInheritsRelay(circleId: String, relayHex: String): Boolean {
        if (relayHex.startsWith("s3:") || relayHex.length != 64) return true
        return runCatching {
            relayScope.inherits(relayHex, circleId,
                { listOf(DEFAULT_CIRCLE) + social.circles().map { it.id } },
                { cid -> scopeMembers(cid) })
        }.getOrDefault(true)
    }

    /** The relays a circle with no relays of its own may be guessed onto: see [RelayScope.fallback].
     *  Never "every active relay" — that put a private circle's mailbox on a friend-operated relay. */
    private fun circleFallbackRelays(circleId: String): List<String> = runCatching {
        val members = relayScope.members(circleId, { listOf(DEFAULT_CIRCLE) + social.circles().map { it.id } }, { cid -> scopeMembers(cid) })
        val lists = relayNodes.toMap().mapValues { (_, v) -> RelayNodeMap.copy(v).filter { isRelayActive(it) && !relayStoodDown(it) } }
        val wired = lists.values.flatten().toSet()
        val unwired = allActiveRelayHexes().filter { it !in wired && !relayStoodDown(it) && it != defaultRelayHex }
        RelayScope.fallback(circleId, members, lists, unwired).filter { !it.startsWith("s3:") && circleInheritsRelay(circleId, it) }
    }.getOrDefault(emptyList())

    /** A circle's contacts as relay operators: their account ids and device ids (never mine). */
    private fun scopeMembers(circleId: String): Set<String> {
        val mineAcct = runCatching { social.myNodeHex() }.getOrNull()?.lowercase()
        val mineDev = runCatching { social.myDeviceNodeHex() }.getOrNull()?.lowercase()
        val out = HashSet<String>()
        for (a in runCatching { social.contactNodeIds(circleId) }.getOrDefault(emptyList())) {
            out.add(a.lowercase())
            for (d in runCatching { social.deviceNodeIdsFor(a) }.getOrDefault(emptyList())) out.add(d.lowercase())
        }
        out.remove(mineAcct); out.remove(mineDev)
        return out
    }

    /** Every distinct ACTIVE relay across all circles + the default — for mesh sync / active transport. */
    private fun allRelays(): List<String> {
        // `relayStoodDown` drops relays that are refusing us outright. They stay ACTIVE and
        // configured — this is not a health verdict — they are just not worth a request until the
        // backoff expires. See noteRefused for why a refusal cannot be retried out of existence.
        val out = relayNodes.values.flatten()
            .filter { isRelayActive(it) && !relayStoodDown(it) }
            .distinct().toMutableList()
        if (defaultRelayHex.isNotEmpty() && isRelayActive(defaultRelayHex) &&
            !relayStoodDown(defaultRelayHex) && !out.contains(defaultRelayHex))
            out.add(defaultRelayHex)
        return out
    }

    /** Every distinct ACTIVE relay this device knows — every active relay ENTRY (INCLUDING those
     *  learned from a sealed announce but not yet wired to any circle), plus every relay referenced
     *  by a circle, plus the all-circles default; deduped, inactive/forgotten excluded. Unlike
     *  [allRelays] (per-circle associations + default only) this also folds in announce-learned
     *  entries, so a selfsync-learned circle with no relay association can still fall back to the
     *  relay it demonstrably reaches. Mirrors desktop `all_active_relay_hexes` / iOS `allRelays()`. */
    private fun allActiveRelayHexes(): List<String> {
        val out = LinkedHashSet<String>()
        for (e in relayEntries.values) if (e.active) out.add(e.hex)
        for (hex in relayNodes.values.flatten()) if (isRelayActive(hex)) out.add(hex)
        if (defaultRelayHex.isNotEmpty() && isRelayActive(defaultRelayHex)) out.add(defaultRelayHex)
        return out.toList()
    }

    private fun relayAvailable(nodeHex: String): Boolean =
        relayHealth[nodeHex]?.available(System.currentTimeMillis()) ?: true

    private fun markRelayOk(nodeHex: String) {
        relayHealth.getOrPut(nodeHex) { RelayHealth() }.recordSuccess()
        markRelaySeen(nodeHex)   // stamp lastSeen so the stale-clock only ticks while truly unseen
        // It answered — so whatever it was refusing us for is over. Drop the stand-down immediately
        // rather than making the user wait out a backoff the relay has already stopped earning.
        noteRelayAccepted(nodeHex)
    }

    private fun markRelayFail(nodeHex: String) {
        relayHealth.getOrPut(nodeHex) { RelayHealth() }.recordFailure(System.currentTimeMillis())
    }

    /** (nodeHex, reachable, isHostedByUs) for every distinct adopted relay — for the UI. */
    fun relaysDetail(): List<Triple<String, Boolean, Boolean>> {
        val hosted = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        return allRelays().map { hex ->
            Triple(hex, relayAvailable(hex), hosted == hex)
        }
    }

    // ---- Hosting: run the circle's relay in-process on this device ----

    private var relayHost: uniffi.haven_ffi.RelayServerHandle? = null
    val hosting = mutableStateOf(false)

    /** Start serving the circle's mailbox from this device + adopt it for every circle. The relay now
     *  ATTACHES to the messaging node's endpoint (one iroh node, two ALPNs) — running a second in-process
     *  iroh node made iroh churn paths unboundedly (the tens-of-GB leak). Relay id == account node id. */
    /**
     * How much of your circles' media this device is willing to keep, and for how long. Hosting a
     * relay used to mean volunteering the whole disk with no way to say otherwise — the FFI simply
     * never exposed the retention haven-net has supported all along. `0` on either means "no limit"
     * for that dimension; with both set the sweep applies whichever frees space first.
     *
     * Defaults are deliberately generous but finite: an unbounded default is how a helpful relay
     * quietly eats a phone. The mailbox TTL is deliberately NOT exposed — undelivered messages are a
     * delivery guarantee, not disposable cache.
     *
     * Read at ATTACH time, so a change applies when the relay next starts; the UI says so rather
     * than pretending a live change took effect.
     */
    const val DEFAULT_MEDIA_MAX_AGE_DAYS = 30
    const val DEFAULT_MEDIA_MAX_BYTES = 32L * 1024 * 1024 * 1024   // 32 GB

    var relayMediaMaxAgeDays: Int
        get() = prefs.getInt("relay.mediaMaxAgeDays", DEFAULT_MEDIA_MAX_AGE_DAYS)
        set(v) { prefs.edit().putInt("relay.mediaMaxAgeDays", v.coerceAtLeast(0)).apply(); bumpRelays() }

    var relayMediaMaxBytes: Long
        get() = prefs.getLong("relay.mediaMaxBytes", DEFAULT_MEDIA_MAX_BYTES)
        set(v) { prefs.edit().putLong("relay.mediaMaxBytes", v.coerceAtLeast(0)).apply(); bumpRelays() }

    fun startHosting() {
        // haven_no_net: hosting is inbound network — it attaches a relay server and opens an HTTP
        // interface on a port. It is also a self-rearming wait: the retry below fires every second
        // until the node exists, and under the flag it never will.
        if (HavenOffline.enabled) return
        if (relayHost != null) return
        val n = node ?: run {
            // Node not up yet — retry shortly; the relay can't exist without the node to attach to.
            scope.launch(Dispatchers.Main) { delay(1000); startHosting() }
            return
        }
        scope.launch {
            val dir = File(appContext.filesDir, "relay").apply { mkdirs() }.absolutePath
            // attachWithLimits, not attach: attach runs media UNLIMITED, which is the whole disk.
            val h = runCatching {
                uniffi.haven_ffi.RelayServerHandle.attachWithLimits(
                    n, dir,
                    relayMediaMaxAgeDays.toUInt(),
                    relayMediaMaxBytes.toULong(),
                )
            }.getOrElse { Log.e(TAG, "relay host attach failed", it); return@launch }
            relayHost = h
            withContext(Dispatchers.Main) { hosting.value = true }
            val nodeHex = h.nodeIdHex()   // == the account node id now
            Log.i(TAG, "hosting circle relay (shared endpoint): ${nodeHex.take(8)}")
            authorizeMembership()   // lock the mailbox to circle members before announcing it
            startRelayHttp(h, nodeHex)   // plain-HTTP media interface (the reliable cross-NAT path)
            adoptRelay(nodeHex)     // use it + tell contacts via frame 19
        }
    }

    /**
     * Serve the hosted relay's store over plain HTTP — the DEFAULT cross-NAT media transport (the
     * iroh blob ALPN drops datagrams on pure-relay cross-NAT paths, so blob dials that must cross a
     * NAT stall ~30s and die). Gated on a per-request signature over the caller's transport key +
     * circle membership — the same check the iroh path runs; the frame-19 token is mixed into that
     * signature rather than sent, so it is a pre-filter and never the authorization. The reachable URLs (LAN + an optional
     * user-configured public URL for port-forward/reverse-proxy/tunnel setups, prefs key
     * `relayPublicUrl`) are stored on our own RelayEntry so every announce carries them.
     */
    private suspend fun startRelayHttp(h: uniffi.haven_ffi.RelayServerHandle, nodeHex: String) {
        val token = relayHttpToken()
        applyHostedLegacyAuth()
        // serveHttp returns the bound port (UShort). Try the fixed port first; if it's taken, fall
        // back to an ephemeral one (0.0.0.0:0). null from BOTH → serve failed.
        val port: Int = (runCatching { h.serveHttp("0.0.0.0:$RELAY_HTTP_PORT", token) }.getOrNull()
            ?: runCatching { h.serveHttp("0.0.0.0:0", token) }.getOrNull())?.toInt()
            ?: run { Log.e(TAG, "relay http serve failed"); return }
        val urls = relayHttpUrls(port)
        if (urls.isEmpty()) { Log.w(TAG, "relay http up on :$port but no reachable URL found"); return }
        Log.i(TAG, "relay http interface on :$port → $urls")
        val e = relayEntries[nodeHex]
        relayEntries[nodeHex] = (e ?: RelayEntry(nodeHex, shortRelayName(nodeHex), true, relayNow(), false))
            .copy(httpUrls = urls, httpToken = token, ownerAdded = true, ownerTrustUnsure = false)
        saveRelayNodes()
    }

    private val RELAY_HTTP_PORT = 8674

    @Volatile private var relayHttpTokenMem: String? = null

    /** Decide and apply the legacy request-signature setting before the hosted relay serves: the owner's
     *  stored choice (none = the default), else the dated default (off for an install created on or after
     *  2027-03-01; an install that already had an account when this was first recorded keeps it on). */
    private fun applyHostedLegacyAuth() {
        runCatching {
            // Recorded at the first run of the app (HavenApplication), before any account existed.
            val installed = InstallRecord.ensure(appContext)
            val explicit = if (prefs.contains(HostedRelayLegacyAuth.EXPLICIT_KEY)) prefs.getBoolean(HostedRelayLegacyAuth.EXPLICIT_KEY, true) else null
            uniffi.haven_ffi.applyHostedRelayLegacyAuth(explicit, installed.toULong())
        }
    }

    /** `(accepted now, the owner's explicit choice)` for the hosted relay's older request signature. */
    fun hostedRelayLegacyAuth(): Pair<Boolean, Boolean?> {
        applyHostedLegacyAuth()
        val explicit = if (prefs.contains(HostedRelayLegacyAuth.EXPLICIT_KEY)) prefs.getBoolean(HostedRelayLegacyAuth.EXPLICIT_KEY, true) else null
        return runCatching { uniffi.haven_ffi.hostedRelayLegacyAuthAllowed() }.getOrDefault(true) to explicit
    }

    /** The owner's switch for the legacy request signature on the relay this phone hosts; `null` goes back
     *  to the default. Applies at once. */
    fun setHostedRelayLegacyAuth(choice: Boolean?) {
        prefs.edit().apply { if (choice == null) remove(HostedRelayLegacyAuth.EXPLICIT_KEY) else putBoolean(HostedRelayLegacyAuth.EXPLICIT_KEY, choice) }.apply()
        applyHostedLegacyAuth()
    }

    /** The persisted bearer token for OUR hosted relay's HTTP interface (generated once, sealed at rest). */
    private fun relayHttpToken(): String {
        relayHttpTokenMem?.let { return it }
        SecretPrefs.migrate(prefs, "contacts", "relayHttpToken")
        SecretPrefs.get(prefs, "contacts", "relayHttpToken")?.takeIf { it.isNotEmpty() }?.let { relayHttpTokenMem = it; return it }
        val bytes = ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }
        val tok = bytes.joinToString("") { "%02x".format(it) }
        SecretPrefs.put(prefs, "contacts", "relayHttpToken", tok)
        relayHttpTokenMem = tok
        return tok
    }

    /**
     * What we tell the circle they can reach this relay's HTTP interface at.
     *
     * A configured public URL wins OUTRIGHT — LAN addresses are not appended to it. The operator has
     * said how members reach this box; adding `192.168.x` behind that only gives every remote member
     * something to try and time out on, which is precisely the failure the CLI relay never had: it
     * announces nothing unless told, so callers go straight to the path that works.
     *
     * With no public URL we still announce LAN addresses, because a member on the SAME network should
     * use them — that is the fast local path and it genuinely works. Remote members discard them on
     * receipt ([httpUrlsFor] keeps a private address only when we are on that /24), so the useless
     * case is filtered by the side that can actually tell. Mirrors iOS `RelayHost.reachableHttpUrls`.
     */
    private fun relayHttpUrls(port: Int): List<String> {
        prefs.getString("relayPublicUrl", null)?.trim()?.takeIf { it.startsWith("http") }
            ?.let { return listOf(it.trimEnd('/')) }
        return lanIPv4s().map { "http://$it:$port" }
    }

    /** Every up, non-loopback, non-link-local IPv4 on this device (iOS `RelayHost.lanIPv4s`). */
    private fun lanIPv4s(): List<String> {
        val out = LinkedHashSet<String>()
        runCatching {
            for (ni in java.net.NetworkInterface.getNetworkInterfaces()) {
                if (!ni.isUp || ni.isLoopback) continue
                for (addr in ni.inetAddresses) {
                    if (addr is java.net.Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {
                        addr.hostAddress?.let { out.add(it) }
                    }
                }
            }
        }
        return out.toList()
    }

    /**
     * Lock each circle's relay mailbox to its members (+ sibling relays) so only members can read or
     * enumerate it — a stranger who learns the relay id gets nothing (audit transport-F4). Called on
     * host start and on membership refresh. Invoked reflectively because the committed bindings
     * (haven_ffi.kt) predate `authorizeCircle`; it activates once android/build-rust.sh regenerates
     * them and no-ops harmlessly until then (parity with meshSync's reflective syncFrom).
     */
    private fun authorizeMembership() {
        val host = relayHost ?: return
        val authorize = runCatching {
            host.javaClass.methods.firstOrNull { it.name == "authorizeCircle" && it.parameterTypes.size == 3 }
        }.getOrNull() ?: return
        val me = runCatching { social.myNodeHex() }.getOrNull() ?: ""
        val myDev = runCatching { social.myDeviceNodeHex() }.getOrNull() ?: ""
        for (c in runCatching { social.circles() }.getOrNull().orEmpty()) {
            val accounts = social.contactNodeIds(c.id).toMutableList()
            if (me.isNotEmpty() && !accounts.contains(me)) accounts.add(me)
            // Authorize each member by their DEVICE node ids too (per-device transport — a peer connects as
            // its device id), keeping the account id for any pre-multidevice peer. Includes MY device id so a
            // sibling can read. De-duplicated. Parity with iOS circleMemberships(); without it a friend on
            // the device transport is "forbidden" at our relay even after we hold their roster.
            val ids = LinkedHashSet<String>()
            for (a in accounts) {
                ids.add(a)
                runCatching { social.deviceNodeIdsFor(a) }.getOrDefault(emptyList()).forEach { ids.add(it) }
            }
            if (myDev.isNotEmpty()) ids.add(myDev)
            runCatching { authorize.invoke(host, c.id, ids.toList(), relaysFor(c.id)) }
        }
    }

    /** A friend announced their signed device roster (type 27). Ingest it so we learn their DEVICE node ids,
     *  then refresh our relay's circle authorization — else a friend on the per-device transport connects
     *  with a device id our member list doesn't recognize and every fetch is "forbidden". */
    private fun handleDeviceRosterAnnounce(body: ByteArray) {
        val status = runCatching { social.ingestRosterWireStatus(body) }.getOrDefault((-1).toByte())
        if (status >= 0) authorizeMembership()
        // CHANGED, not merely known — but scoped: drain the engine's epoch_moved flag instead of
        // force-resealing every circle (~100s per trigger; the android echo/full-photo lag).
        if (status > 0) drainEpochMoved()
    }

    /** `resealAfterEpochChange` for callers outside this object (SelfSyncCoordinator).
     *  Explicit `Unit` on purpose: an expression body here made the inferred type participate in
     *  overload resolution elsewhere in the file and broke inference at unrelated call sites. */
    internal fun resealAfterEpochChangePublic(): Unit {
        drainEpochMoved()
    }

    /** Scoped repair: consume the engine's per-circle epoch-moved flags and re-seal ONLY those
     *  circles. When a roster event lands before the keying actually advances, the flag is still
     *  unset here — the identical drain in pollMailbox catches it within a cycle. */
    private fun drainEpochMoved() {
        val moved = runCatching { social.takeEpochMovedCircles() }.getOrDefault(emptyList())
        if (moved.isNotEmpty()) resealAfterEpochChange(moved)
    }

    fun stopHosting() {
        runCatching { relayHost?.close() }
        relayHost = null
        hosting.value = false
    }

    /**
     * Mesh anti-entropy: if we host an in-app relay, pull every sealed blob each adopted SIBLING
     * relay holds that we lack, so the mailbox self-replicates across relays — any relay can then
     * join/leave freely without losing the circle's data. Parity with desktop engine.mesh_sync.
     *
     * Calls the core's `RelayServerHandle::sync_from(peerNodeHex) -> u32` FFI per sibling. The
     * generated uniffi bindings (haven_ffi.kt) currently PREDATE sync_from (they only expose
     * nodeIdHex), so we invoke it reflectively: this compiles + runs against the current .so once
     * the bindings are regenerated (android/build-rust.sh), and no-ops harmlessly until then.
     */
    /** Hand each relay of a circle THAT circle's other relays, so replication is symmetric.
     *  Per circle, never the whole pool: a relay taught as a sibling may replicate that circle's
     *  mailbox, so the flat pool made a friend's relay adopted for ONE shared circle a mirror of
     *  every other circle we are in (and kept it mirroring one we were removed from). Best-effort
     *  and silent: an older relay has no such verb. Apple parity (`SiblingTeachPlan`). */
    private suspend fun teachSiblingRelays(pool: List<String>, myHex: String) {
        val live = pool.filter { it.length == 64 }.map { it.lowercase() }.toSet()
        if (live.size < 2) return   // nothing to teach when we're the only relay
        val circleIds = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        for ((target, lessons) in siblingTeachPlan(circleIds, { relaysFor(it) }, live, myHex)) {
            val client = relayClientFor(target) ?: continue
            for ((cid, siblings) in lessons) {
                runCatching { client.teachRelays(cid, siblings) }
            }
        }
    }

    private suspend fun meshSync() {
        val host = relayHost ?: return
        authorizeMembership()   // keep the allow-list fresh as membership / relays change
        val myHex = runCatching { host.nodeIdHex() }.getOrNull() ?: return
        val syncFrom = runCatching {
            host.javaClass.methods.firstOrNull {
                it.name == "syncFrom" && it.parameterTypes.size == 1 &&
                    it.parameterTypes[0] == String::class.java
            }
        }.getOrNull() ?: return   // bindings predate sync_from — skip until regenerated
        // Teach every relay in the pool about the others. We already pull from all of them; a
        // HEADLESS relay knew only the `--peer` hexes its operator typed, so it never pulled back
        // and anything uploaded while it was offline stayed missing there. Apple parity.
        teachSiblingRelays(allRelays().filter { it.length == 64 } + myHex, myHex)
        for (peer in allRelays()) {
            if (peer == myHex || !relayAvailable(peer)) continue
            val pulled = runCatching {
                // sync_from is `async fn` → uniffi generates a `suspend` method, surfaced over JNA
                // as a method returning a value (the bindings drive the future). Reflective call.
                val r = syncFrom.invoke(host, peer)
                if (r is Number) r.toLong() else 0L
            }.getOrDefault(0L)
            if (pulled > 0L) {
                markRelayOk(peer)
                withContext(Dispatchers.Main) { relayActive.value = true }
            }
        }
    }

    /** [evenIfResting]: for what someone just posted, a relay that failed a moment ago is asked all the same. */
    private suspend fun relayClientFor(nodeHex: String, evenIfResting: Boolean = false): RelayClient? = relayMutex(nodeHex).withLock {
        if (HavenOffline.enabled) return null   // haven_no_net: no dials
        relayClients[nodeHex]?.let { return it }
        // NEVER dial our OWN account node id. Relays now share the account node id, and same-account
        // sibling devices share it too — so dialing it is a self-dial, which sends iroh's path discovery
        // into a tight loop (open_path_on_all_conns), exploding memory by tens of GB — THE runaway leak.
        // We never need a client to ourselves. (Was guarded ONLY while hosting, so a non-hosting device —
        // or a second device — still self-dialed.) Same root cause + fix as iOS/macOS.
        val mine = runCatching { node?.nodeIdHex() ?: social.myNodeHex() }.getOrNull()?.trim()?.lowercase()
        if (!mine.isNullOrEmpty() && nodeHex.trim().lowercase() == mine) return null
        // We CONNECT as our ACCOUNT identity (core.seed) below, so dialing a relay whose id == our own ACCOUNT
        // id is the account dialing itself — the same path-discovery runaway. Under device-seed transport the
        // guard above only catches our DEVICE id, so a stale relay entry equal to our account id would leak.
        val myAccount = runCatching { social.myNodeHex() }.getOrNull()?.trim()?.lowercase()
        if (!myAccount.isNullOrEmpty() && nodeHex.trim().lowercase() == myAccount) return null
        if (runCatching { relayHost?.nodeIdHex() }.getOrNull() == nodeHex && nodeHex.isNotEmpty()) return null
        // Skip a relay that's in its backoff window — try the others instead.
        if (!evenIfResting && !relayAvailable(nodeHex)) return null
        // Dial over our NODE's WARM, DERP-established endpoint (node.relayClient) instead of a fresh
        // RelayClient.connect endpoint that cold-starts DERP on every fetch — the reason cross-network relay
        // GETs timed out (30s) while messaging showed "Connected · Relay". Reusing the warm endpoint is what
        // lets media actually fetch over the internet. Parity with the iOS RelayHost change.
        val c = runCatching { node?.relayClient(nodeHex) }.getOrNull()
        if (c == null) { markRelayFail(nodeHex); return null }
        markRelayOk(nodeHex)
        relayClients[nodeHex] = c
        c
    }

    /** On a put/list/get failure: back the relay off and drop its cached connection. */
    private suspend fun relayFailed(nodeHex: String) = relayMutex(nodeHex).withLock {
        markRelayFail(nodeHex)
        runCatching { relayClients.remove(nodeHex)?.close() }
        Unit
    }

    private fun mailboxKey(circleId: String, env: ByteArray): String = HavenKeys.mailboxKey(circleId, env)

    private sealed interface Small {
        /** [base] null: over the direct connection. */
        data class Took(val base: String?) : Small
        data object Refused : Small
        data object Unreachable : Small
    }
    /** Get something small to one relay, by every way there is ([QuickSend.ways]): for what someone just posted. An
     *  address, or a relay, that failed a moment ago is asked all the same. */
    private suspend fun sendSmall(nodeHex: String, key: String, body: ByteArray): Small {
        val entry = relayEntries[nodeHex]?.takeIf { !HavenOffline.enabled && it.httpToken.isNotEmpty() }
        val urls = entry?.httpUrls?.filter { urlPlausiblyReachable(it) }.orEmpty()
        val at = System.currentTimeMillis()
        val ways = QuickSend.ways(urls, urls.filterTo(HashSet()) { (httpUrlBad[it] ?: 0L) >= at })
        val failed = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        suspend fun over(base: String): Small = withContext(Dispatchers.IO) {
            val r = relayHttpPut(base, entry!!.httpToken, key, body)
            when {
                r.isSuccess -> { httpUrlBad.remove(base); Small.Took(base) }
                r.exceptionOrNull() is RelayForbidden -> Small.Refused
                else -> { failed.add(base); Small.Unreachable }
            }
        }
        val tries = ways.map { way -> suspend {
            when (way) {
                is QuickSend.Way.Address -> over(way.base)
                // It didn't hang, it failed: a new connection would do no better.
                is QuickSend.Way.Again -> if (way.base in failed) Small.Unreachable else over(way.base)
                QuickSend.Way.Direct -> {
                    val client = relayClientFor(nodeHex, evenIfResting = true)
                    if (client == null) Small.Unreachable
                    else runCatching { client.put(key, body) }.fold({ Small.Took(null) }, {
                        when {
                            isForbiddenError(it) -> Small.Refused
                            it is kotlinx.coroutines.CancellationException -> throw it
                            else -> { relayFailed(nodeHex); Small.Unreachable }
                        }
                    })
                }
            }
        } }
        val got = QuickSend.race(scope, tries, QuickSend.nextWayMs(body.size), QuickSend.giveUpMs(body.size)) { all -> all.values.any { it != Small.Unreachable } }
        val answer = got.values.firstOrNull { it is Small.Took } ?: got.values.firstOrNull { it != Small.Unreachable } ?: Small.Unreachable
        // What goes next doesn't start with an address that said nothing while another way worked.
        ways.forEachIndexed { i, w -> if (w is QuickSend.Way.Address && i !in got && (got.isEmpty() || got.keys.any { it > i })) failed.add(w.base) }
        (answer as? Small.Took)?.base?.let { failed.remove(it) }
        failed.forEach { markHttpUrlBad(it) }
        return answer
    }

    /** One relay's copy of something just written. True once it is there. */
    private suspend fun putEventNow(nodeHex: String, key: String, env: ByteArray, hostedHex: String?): Boolean {
        if (nodeHex.startsWith("s3:")) {
            val cfg = StorageStore.s3Config(appContext) ?: return false
            return runCatching { uniffi.haven_ffi.s3Put(cfg, key, env) }
                .onSuccess { markRelaySeen(nodeHex); markMailboxSeen("put:$nodeHex|$key") }
                .onFailure { Log.d(TAG, "s3 relay put failed ($nodeHex): ${it.message}") }.isSuccess
        }
        // Our OWN hosted relay: store directly into the local mailbox (no iroh self-dial).
        if (hostedHex != null && nodeHex == hostedHex) {
            return runCatching { relayHost?.localPut(key, env) }.onSuccess { markMailboxSeen("put:$nodeHex|$key") }.isSuccess
        }
        return when (sendSmall(nodeHex, key, env)) {
            is Small.Took -> { markRelayOk(nodeHex); confirmEnrollment(nodeHex); markMailboxSeen("put:$nodeHex|$key"); true }
            Small.Refused -> { noteRefused(nodeHex, "mailbox put"); false }
            Small.Unreachable -> false
        }
    }

    /** [now]: someone has just written it. Pauses after earlier failures don't count then, and no way to a relay is
     *  waited out before the next is tried ([QuickSend]). */
    /** Drop a sealed event into the circle's mailbox (Haven relay node and/or S3 pre-signed pool). */
    internal suspend fun uploadEvent(circleId: String, env: ByteArray, now: Boolean = false): Boolean {
        // Skip anything already confirmed in a mailbox: envelopes re-seal deterministically now, so
        // a backfill reproduces the same content-addressed key and the persisted seen-set makes the
        // whole re-upload a no-op instead of a network sweep (and, before determinism, a fresh
        // mailbox entry per event per run — the bloat behind the slow cold start).
        val key = mailboxKey(circleId, env)
        ensureSeenMailboxLoaded()
        // Landed once = durable (content-addressed; the global key mark is set only on success) —
        // without this a retry pass re-checking an already-landed envelope would misreport failure.
        if (seenMailbox.contains(key)) return true
        var landed = false
        // S3 pre-signed pool (the BYO-bucket path many circles use).
        if (Presign.hasBootstrap(circleId)) {
            if (Presign.uploadEvent(circleId, nodeIdHex, env)) {
                landed = true
                withContext(Dispatchers.Main) { relayActive.value = true }
            }
        }
        // Mirror to EVERY configured Haven relay (redundancy). Content-addressed keys make
        // re-puts idempotent, and a relay in backoff is skipped — graceful fallback.
        // SYMMETRIC with pollMailbox's ephemeral fallback: a selfsync-learned circle whose winning
        // record carried an EMPTY relay list has NO key in relayNodes, so relaysFor() is empty and
        // an authored event (post OR reaction/comment — all funnel through afterAuthor) would upload
        // to ZERO relays; relay-only members (cross-NAT peers, the matrix stub) would never receive
        // it. Fall back to every ACTIVE relay this device knows (s3 handled by the Presign leg
        // above). Ephemeral by design: never writes relayNodes.
        val relayHexes = relaysFor(circleId).ifEmpty {
            if (relayNodes.containsKey(circleId)) emptyList()
            else circleFallbackRelays(circleId)
        }
        // One info line per authored upload so a future empty-relay-set drop (relays=0 → nothing
        // reaches relay-only members) is visible in logcat instead of silently vanishing.
        Log.i(TAG, "uploadEvent circle=${circleId.take(16)} relays=${relayHexes.size}")
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        // PER-(relay,key) skip (iOS parity): the old global "seen once anywhere -> skip forever"
        // starved every relay adopted, recovered, or GC-swept AFTER a key first landed. The
        // epoch-head KEY COMMIT has a stable content-addressed key, so it landed once long ago
        // and never reached the relay a peer actually polls -- their copy of every event sealed
        // under that epoch buffered in pending_epoch forever (the content blackout's sender half).
        val unlanded = relayHexes.filter { !seenMailbox.contains("put:$it|$key") }
        if (relayHexes.isNotEmpty() && unlanded.isEmpty()) return true
        // Someone has just written it: all relays at once. One after the other, a post stood behind every relay that was
        // away until each way to it had run out of time, with a good one next in line. What is still under way when one
        // has it goes on.
        if (now) {
            val took = QuickSend.race(scope, unlanded.map { n -> suspend { runCatching { putEventNow(n, key, env, hostedHex) }.getOrDefault(false) } },
                gapMs = 0, capMs = 60_000, graceMs = QuickSend.OTHERS_MS, letFinish = true) { true in it.values }
            if (true in took.values) { landed = true; withContext(Dispatchers.Main) { relayActive.value = true } }
        } else for (nodeHex in unlanded) {
            // S3-bucket relay (store-and-forward): PUT the sealed blob straight into the bucket via the
            // direct S3 FFI using the device-local creds (StorageStore). Content-addressed key.
            if (nodeHex.startsWith("s3:")) {
                val cfg = StorageStore.s3Config(appContext) ?: continue
                runCatching { uniffi.haven_ffi.s3Put(cfg, key, env) }
                    .onSuccess { landed = true; markRelaySeen(nodeHex); markMailboxSeen("put:$nodeHex|$key"); withContext(Dispatchers.Main) { relayActive.value = true } }
                    .onFailure { Log.d(TAG, "s3 relay put failed ($nodeHex): ${it.message}") }
                continue
            }
            // Our OWN hosted relay: store directly into the local mailbox (no iroh self-dial).
            if (hostedHex != null && nodeHex == hostedHex) {
                runCatching { relayHost?.localPut(key, env) }.onSuccess { landed = true; markMailboxSeen("put:$nodeHex|$key") }
                withContext(Dispatchers.Main) { relayActive.value = true }
                continue
            }
            // Relay HTTP interface FIRST (the reliable cross-NAT path — a cloudflared / free-CF /
            // LAN-NAS relay never iroh-dials), else the iroh dial. Same ladder as hello-put + the
            // mailbox poll. uploadEvent was the one mailbox-WRITE path still iroh-only, so an
            // authored envelope (post OR reaction/comment) could only ride the iroh blob ALPN —
            // which drops on pure-relay cross-NAT paths — and never reached an HTTP-only relay:
            // relay-only members (cross-NAT peers, the matrix stub) lost this device's events. The
            // send half of the poll side's "put via HTTP, polled via iroh, nothing landed" fix.
            var putOk = false
            val entry = relayEntries[nodeHex]
            if (entry != null) {
                for (base in httpUrlsFor(entry)) {
                    val r = relayHttpPut(base, entry.httpToken, key, env)
                    if (r.isSuccess) {
                        markRelayOk(nodeHex); landed = true; putOk = true
                        confirmEnrollment(nodeHex)
                        markMailboxSeen("put:$nodeHex|$key")
                        withContext(Dispatchers.Main) { relayActive.value = true }
                        break
                    }
                    // Same store behind every URL — a membership refusal stands; don't fall through
                    // to iroh (it runs the same gate) and let the roster republish + next tick land.
                    if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "mailbox put"); putOk = true; break }
                    markHttpUrlBad(base)
                }
            }
            if (!putOk) {
                val client = relayClientFor(nodeHex) ?: continue
                runCatching { client.put(key, env) }
                    .onSuccess {
                        landed = true
                        markRelayOk(nodeHex)
                        confirmEnrollment(nodeHex)
                        markMailboxSeen("put:$nodeHex|$key")
                        withContext(Dispatchers.Main) { relayActive.value = true }
                    }
                    .onFailure {
                        Log.d(TAG, "mailbox put failed ($nodeHex): ${it.message}")
                        // The expected 403 of a relay pending enrollment is not an outage.
                        if (!(isForbiddenError(it) && absorbPendingRefusal(nodeHex))) relayFailed(nodeHex)
                    }
            }
        }
        if (landed) markMailboxSeen(key)
        // One outcome line per authored upload: which relays now hold the event and which do not.
        // A relay-only reader (the matrix stub) only ever sees what landed on ITS relay, so a silent
        // miss there reads as "the post never arrived" with nothing in the log to say why.
        val heldNow = relayHexes.filter { seenMailbox.contains("put:$it|$key") }
        Log.i(TAG, "uploadEvent result landed=$landed on=[${heldNow.joinToString { it.take(8) }}] " +
            "missing=[${relayHexes.filterNot { it in heldNow }.joinToString { it.take(8) }}] key=${key.take(8)}")
        return landed
    }

    /** Re-upload every post I authored in a circle (for members who were offline when I posted).
     *  `eventsToo = false` skips the event re-seal (a hybrid signature per event) and only enqueues
     *  media — used by the 2-minute sync tick, which needs media freshness but not a daily-enough
     *  event sweep. */
    private suspend fun backfillMailbox(circleId: String, eventsToo: Boolean = true) {
        // Mirror uploadEvent's fallback: a selfsync-learned circle with no relayNodes association
        // still has somewhere to land if this device knows any active relay, so the catch-up sweep
        // must not short-circuit it the way a truly relay-less, S3-less circle is skipped.
        val hasRelay = relaysFor(circleId).isNotEmpty() ||
            (!relayNodes.containsKey(circleId) && circleFallbackRelays(circleId).isNotEmpty())
        if (!hasRelay && !Presign.hasBootstrap(circleId)) return
        if (eventsToo) {
            val envs = runCatching { social.exportMyEnvelopes(circleId) }.getOrDefault(emptyList())
            durableKeyState()
            for (env in envs) uploadEvent(circleId, env)
            // TOUCH the same refs on every relay so mailbox GC keeps them (uploadEvent is
            // seen-set-skipped once an envelope landed ONCE — without this, nothing would ever
            // refresh a live entry and the relay's 30-day TTL would eat real history). Misses
            // are re-PUT, so the daily refresh also repairs a relay that lost our entries.
            refreshMailboxKeys(circleId, envs)
        }
        // Also push the media bytes of anything I've posted here that I still hold locally — through
        // the serial media queue so several circles backfilling at once can't stack full blobs in RAM.
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        // Offer only what the ledger does not already confirm on every relay this circle publishes to
        // — a blob downloaded from a relay is recorded there now (fetchAndAccept), so a recovered
        // history is not re-offered. My media already on a relay is MIRRORING (background priority),
        // and only a few such refs per sweep, so a big recovered history trickles instead of saturating.
        // O(relays) per ref via the ledger's HashSet — never a scan of the whole ledger per ref.
        val wanted = relaysFor(circleId)
        val own = ownHostedRelayHex()
        val known = (wanted + mediaRelaysFor(circleId)).distinct()
        // What the record says is stored is looked at again, a few items a sweep.
        auditStoredMedia(circleId, feed.flatMap { item ->
            (if (item.isMe) item.media else emptyList()) + item.comments.filter { it.isMe }.flatMap { it.media }
        }.distinct())
        var mirrors = 0
        for (item in feed) if (item.isMe) item.media.forEach { ref ->
            if (!LocalMedia.has(ref)) return@forEach
            val held = known.filter { isBackedUp(it, ref) }.toSet()
            val remote = held.any { it != own }
            if (!MediaHolding.needsBackfill(wanted, held, remote)) return@forEach
            if (MediaHolding.isBackgroundMirror(true, remote) && mirrors++ >= MediaHolding.MIRROR_PER_SWEEP) return@forEach
            enqueueBackup(circleId, ref, mine = true)
        }
    }

    private val auditing = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * My own chunked media that a relay is recorded as holding: is it still whole there? A record of
     * an upload was never looked at again, so a window lost afterwards stayed lost: every reader got
     * "not found" for it, and this device believed it was stored. A few per sweep; one found whole is
     * not looked at again for a week.
     *
     * Only a PARTIAL copy is repaired. An item gone altogether is left alone: a relay whose owner
     * limits its storage removes old media, and sending it back would undo that. [mine] must be
     * media I posted: mine is the copy that says who may open it.
     */
    private suspend fun auditStoredMedia(circleId: String, mine: List<String>) {
        if (HeavyWorkMonitor.current.suspendHeavyIO || !auditing.compareAndSet(false, true)) return
        try {
            val prefs = appContext.getSharedPreferences("haven.mediaaudit", Context.MODE_PRIVATE)
            val hosted = ownHostedRelayHex()
            val dests = mediaRelaysFor(circleId).filter { !it.startsWith("s3:") && it != hosted }
            val candidates = mine.filter { ownCopyIsChunked(it) }.flatMap { ref ->
                dests.filter { isBackedUp(it, ref) }.map { node ->
                    (node to ref) to prefs.getLong("$node|$ref", 0L).takeIf { it > 0L }
                }
            }
            val now = nowMs().toLong()
            for ((node, ref) in MediaHolding.pickForAudit(candidates, now, MediaHolding.AUDIT_PER_PASS)) {
                val entry = relayEntries[node] ?: continue
                val base = httpUrlsFor(entry).firstOrNull() ?: continue
                when (probeHttpHold(ref, base, entry.httpToken)) {
                    MediaHolding.Verdict.COMPLETE, MediaHolding.Verdict.ABSENT ->
                        prefs.edit().putLong("$node|$ref", now).apply()
                    MediaHolding.Verdict.INCOMPLETE -> {
                        Log.w("MediaSync", "media audit: relay ${node.take(8)} holds only part of ${ref.take(12)} — sending it again")
                        // With no record of windows already sent, every one goes up again from one
                        // copy (windows of two seals would join into something nobody can open), the
                        // manifest last. Not stamped: once re-sent it is checked again.
                        forgetBackedUpCopy(node, ref)
                        clearUploaded(node, ref)
                        enqueueBackup(circleId, ref, mine = true)
                    }
                    MediaHolding.Verdict.REFUSED, MediaHolding.Verdict.UNREACHABLE -> {}
                }
            }
        } finally {
            auditing.set(false)
        }
    }

    /** Refresh the liveness of my envelopes on every iroh relay serving a circle — ONE batched
     *  TOUCH per relay; the relay bumps their GC clocks and replies with the keys it does NOT
     *  hold, which are re-PUT (refresh doubles as repair). Deliberately ignores the seen-set:
     *  "seen" means uploaded once, and this exists precisely to re-assert what already exists.
     *  S3 pseudo-relays have no GC, and our own hosted relay is touched locally (no self-dial). */
    private suspend fun refreshMailboxKeys(circleId: String, envs: List<ByteArray>) {
        if (envs.isEmpty()) return
        val byKey = envs.associateBy { mailboxKey(circleId, it) }
        val keys = byKey.keys.toList()
        val prefix = "haven/mailbox/$circleId/"
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        for (nodeHex in relaysFor(circleId)) {
            if (nodeHex.startsWith("s3:")) continue
            if (hostedHex != null && nodeHex == hostedHex) {
                val misses = runCatching { relayHost?.localTouch(keys) }.getOrNull() ?: continue
                for (k in misses) byKey[k]?.let { env -> runCatching { relayHost?.localPut(k, env) } }
                continue
            }
            val client = relayClientFor(nodeHex) ?: continue
            val result = runCatching { client.touch(prefix, keys) }
            val misses = result.getOrNull()
            if (misses == null) {
                // Unreachable, or a pre-GC relay without TOUCH — it isn't sweeping, skip safely.
                Log.d(TAG, "mailbox touch failed ($nodeHex): ${result.exceptionOrNull()?.message}")
                continue
            }
            markRelayOk(nodeHex)
            for (k in misses) byKey[k]?.let { env -> runCatching { client.put(k, env) } }
        }
    }

    /** Ensure the relay holds this circle's FULL history (every event + every media blob I hold,
     *  not just my own) ASAP, so a newly-added member who can't receive it directly can pull it from
     *  the relay — no fragmented posts. Parity with iOS backfillMailboxMedia. No-op without a mailbox. */
    private suspend fun backfillHistoryToRelay(circleId: String) {
        if (relaysFor(circleId).isEmpty() && !Presign.hasBootstrap(circleId)) return
        val history = runCatching { social.syncEnvelopes(circleId) }.getOrDefault(emptyList())
        durableKeyState()
        for (env in history) {
            uploadEvent(circleId, env)
        }
        val refs = LinkedHashMap<String, Boolean>()   // ref → mine
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        for (item in feed) {
            item.media.forEach { refs.putIfAbsent(it, item.isMe) }
            item.comments.forEach { c -> c.media.forEach { refs.putIfAbsent(it, c.isMe) } }
        }
        // Serialized: enqueue each blob to the single media queue so the whole-library backfill (and
        // any concurrent per-circle backfills) load at most one full media file into RAM at a time.
        // Tagged with authorship so a friend's media rides as background mirroring.
        for ((ref, mine) in refs) if (LocalMedia.has(ref)) enqueueBackup(circleId, ref, mine = mine)
    }

    /** Control-plane keys rank first — they unlock everything else (iOS pullMailbox parity). */
    private fun mailboxKeyRank(key: String): Int = HavenKeys.mailboxKeyRank(key)

    /** Poll every circle's mailbox; ingest envelopes we haven't seen. */
    suspend fun pollMailbox() {
        // haven_no_net: reached from `SyncWorker`, which `HavenApplication.onCreate` schedules —
        // and that Application is created in the instrumented-test process too.
        if (HavenOffline.enabled) return
        if (!ready) return
        // THE EPOCH MOVED -> re-seal my history under it, so anyone who joined or advanced past the
        // old epoch can still read what I already posted. Asked of the engine directly rather than
        // inferred from a roster change: the epoch also advances on periodic rotation and on tree
        // commits that carry no roster change, and those left peers holding envelopes they could
        // never open. Consuming, so it fires once per advance.
        run {
            val moved = runCatching { social.takeEpochMovedCircles() }.getOrDefault(emptyList())
            if (moved.isNotEmpty()) resealAfterEpochChange(moved)
        }
        // SINGLE-FLIGHT (iOS parity): overlapping sweeps both LIST before either finishes
        // marking, so they GET + ingest the same backlog twice — with a big backlog that
        // stacks duplicate work faster than it drains (the 55 GB relay-hosting-Mac spiral).
        // A poll that arrives mid-sweep coalesces into ONE follow-up sweep.
        if (!pollMailboxInFlight.compareAndSet(false, true)) {
            pollMailboxQueued.set(true)
            return
        }
        try {
            pollMailboxOnce()
            while (pollMailboxQueued.compareAndSet(true, false)) pollMailboxOnce()
        } finally {
            pollMailboxInFlight.set(false)
        }
    }

    private val pollMailboxInFlight = java.util.concurrent.atomic.AtomicBoolean(false)
    private val launchHeadsPublished = java.util.concurrent.atomic.AtomicBoolean(false)
    private val pollMailboxQueued = java.util.concurrent.atomic.AtomicBoolean(false)

    private suspend fun pollMailboxOnce() {
        resumeHeldAlerts()
        ensureSeenMailboxLoaded()
        repairMailboxSeenOnce()
        repairStormBurnedSeenOnce()
        // Publish every circle's epoch HEAD (roster + current key commit) once per launch (iOS
        // parity): a member who hasn't posted since a relay was adopted/recovered/GC-swept never
        // re-offers the commit, and peers buffer every event of theirs forever. Cheap: cached
        // commit + per-(relay,key) upload marks make repeats a no-op.
        if (launchHeadsPublished.compareAndSet(false, true)) {
            for (cid in runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())) {
                val heads = runCatching { social.exportEpochHead(cid) }.getOrDefault(emptyList())
                durableKeyState()
                for (head in heads) {
                    uploadEvent(cid, head)
                }
            }
        }
        var changed = false
        // Whether ANY receive() ran this pass. receive() can change engine state without reporting
        // a new event — an envelope that arrives before its key commit is BUFFERED in
        // pending_epoch and returns false — so persisting only `if (changed)` dropped those
        // buffers on process death and the eventual commit had nothing left to unlock (delivery
        // gap; mirror of desktop engine.rs pollMailbox).
        var receiveRan = false
        // NEW envelopes this pass — fan out to my other linked devices after ingest. Mailbox was
        // the hole in receive-time fan-out: a friend's post landed on whichever of my devices
        // polled first and never reached the rest when their mailbox auth/relay set differed.
        val newlyIngested = ArrayList<Pair<String, ByteArray>>()
        // Relays are read side by side; what they hand over is taken in one at a time, under this lock.
        val ingest = Mutex()
        // The same envelope waits on several relays: once taken in, the others' copies are not fetched.
        val takenIn: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
        var shownAtMs = 0L
        var mediaAskedAtMs = 0L
        var savedAtMs = System.currentTimeMillis()
        /** SHOW WHAT IS HERE. Everything used to appear at the end of the whole pass, so one relay that was
         *  away, or a long backlog over a slow link, kept every post back. Call with [ingest] held. */
        suspend fun showProgress() {
            if (!changed) return
            val now = System.currentTimeMillis()
            if (now - shownAtMs >= 700) {
                shownAtMs = now
                withContext(Dispatchers.Main) { feedVersion.value++ }
            }
            if (now - mediaAskedAtMs >= 3_000) {
                mediaAskedAtMs = now
                scope.launch { runCatching { requestMissingMedia() } }
            }
            // Same order as at the end of the pass: the engine's state first, then what it covers is marked seen.
            // Every mark was added under this lock, so each one belongs to something the save holds.
            if (now - savedAtMs >= 5_000 && persist()) {
                while (true) markMailboxSeen(pendingSeenMarks.poll() ?: break)
                savedAtMs = System.currentTimeMillis()
            }
        }
        fun ingestMailboxEnv(circleId: String, env: ByteArray): Boolean {
            receiveRan = true
            if (!runCatching { social.receive(circleId, env) }.getOrDefault(false)) return false
            newlyIngested.add(circleId to env)
            notifyInbound(circleId)
            return true
        }
        val meAcct = nodeIdHex.lowercase()
        val meDev = runCatching { social.myDeviceNodeHex() }.getOrDefault("").lowercase()
        /**
         * Claim ONLY hellos addressed to one of MY ids: my account hex (the canonical slot) or my
         * transport device id (transition senders addressed per dial target). A hello addressed
         * to any OTHER id — another member, a sibling device, a STALE id of mine — is not ours to
         * touch. The old "someone else's — just mark" burned those slots forever on whichever
         * device polled first, which is exactly how circle invites vanished; leave them for their
         * owners (or the relay TTL). Non-hello keys always pass (iOS shouldFetchHello parity).
         */
        fun helloSlotIsMine(key: String): Boolean {
            val marker = "/__hello__/"
            val i = key.indexOf(marker)
            if (i < 0) return true
            val to = key.substring(i + marker.length).substringBefore('/').lowercase()
            return to == meAcct || to == meDev
        }
        /**
         * Route ONE fetched mailbox blob and answer whether its key may be marked seen.
         *  • `__hello__` addressed to me → [handleHello]; marked seen ONLY when CONSUMED (applied
         *    or deliberately dropped) — a HELD hello (approval gate, engine hiccup) keeps its
         *    mailbox slot so the next poll retries; marking it here is how a circle grant riding
         *    a hello from a not-yet-approved contact evaporated forever (E2E stub / hosting-Mac
         *    symptom, iOS pullMailbox parity). Addressed to someone else → untouched, never marked.
         *  • `__relay__` → the durable frame-19 relay announce ([handleRelayNode]) — friends who
         *    can't iroh-dial the host still learn the relay + public media URL from the mailbox.
         *  • content → `receive()`; marked ONLY on a successful ingest, so an envelope buffered
         *    ahead of its key commit is retried instead of burned (desktop engine.rs parity —
         *    the old mark-at-fetch is what left DMs delivered-but-invisible).
         */
        suspend fun routeMailboxEntry(circleId: String, key: String, env: ByteArray): Boolean {
            when {
                key.contains("/__hello__/") -> {
                    val parts = key.split("/")
                    val i = parts.indexOf("__hello__")
                    val toShort = if (i >= 0 && parts.size > i + 1) parts[i + 1].take(8) else "?"
                    val fromShort = if (i >= 0 && parts.size > i + 2) parts[i + 2].take(8) else "?"
                    if (!helloSlotIsMine(key)) {
                        // Belt-and-suspenders for envelopes that reached here through an older
                        // fetch path — the poll loops below skip these before the GET.
                        Log.i(TAG, "hello claim SKIPPED (addressed to $toShort, not me) from=$fromShort circle=${circleId.take(12)}")
                        return false
                    }
                    val outcome = handleHello(env, viaNearby = false, senderDevice = null)
                    // The claim decision, visible: consumed slots are marked seen, held ones retry.
                    Log.i(TAG, "hello claim ${if (outcome.consumed) "CONSUMED" else "HELD"} (${outcome.why}) from=$fromShort to=$toShort circle=${circleId.take(12)}")
                    return outcome.consumed
                }
                key.contains("/__relay__/") -> {
                    handleRelayNode(env)
                    return true
                }
                else -> {
                    if (ingestMailboxEnv(circleId, env)) { changed = true; return true }
                    // Duplicate (nothing changed), BUFFERED durably in pending_epoch (persisted
                    // below — receiveRan), or garbage that identical bytes can never improve: mark
                    // seen either way. Leaving false-returns unseen re-fetched and re-decrypted the
                    // same envelopes on every poll forever once slot convergence made re-applied
                    // key commits honest no-ops (the instant-beachball / 6 GB relay-hosting Mac).
                    return true
                }
            }
        }
        // S3 pre-signed pools (the BYO-bucket path).
        for (circleId in Presign.circles()) {
            val items = runCatching { Presign.poll(circleId, seenMailbox) }.getOrDefault(emptyList())
            if (items.isNotEmpty()) withContext(Dispatchers.Main) { relayActive.value = true }
            for ((key, env) in items.sortedBy { mailboxKeyRank(it.first) }) {
                if (key.contains("/__live__/")) continue   // call frames — the in-call poll's lane
                if (!helloSlotIsMine(key)) continue         // another id's hello slot — not ours to claim (or burn)
                if (routeMailboxEntry(circleId, key, env)) pendingSeenMarks.add(key)
            }
        }
        // (circleId, relayNodeHex) for every circle × every configured relay — reading from all of
        // them means a message present on ANY reachable relay still arrives. seenMailbox is keyed
        // by the content-addressed key, so the same envelope mirrored on several relays is
        // ingested exactly once (dedup by content key).
        val relayTargets: List<Pair<String, String>> = relayNodes.toMap()
            .flatMap { (cid, list) -> list.filter { isRelayActive(it) }.map { cid to it } }
            .let { base ->
                // The all-circles default applies to every circle that hasn't already listed it.
                val def = defaultRelayHex
                if (def.isNotEmpty() && isRelayActive(def)) {
                    val extra = relayNodes.keys.filter { cid -> base.none { it.first == cid && it.second == def } }
                        .filter { cid -> circleInheritsRelay(cid, def) }
                        .map { it to def }
                    base + extra
                } else base
            }
            .let { base ->
                // Circles the ENGINE holds but no relay announce / synced circle record has wired
                // yet — a fresh selfsync-learned circle whose winning record carried an EMPTY relay
                // list. Un-polled they stay content-less forever (the linked-device receive gap that
                // matches the upload gap above), so read them from every ACTIVE relay this device
                // knows. Ephemeral by design: relayNodes only ever learns real associations from
                // announces/sync, never these fallback guesses. Symmetric with uploadEvent + desktop
                // engine.rs poll_mailbox.
                val engineCircles = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
                val extra = engineCircles
                    .filter { cid -> !relayNodes.containsKey(cid) }
                    .flatMap { cid -> (relaysFor(cid) + circleFallbackRelays(cid)).distinct().map { cid to it } }
                    .filter { (cid, hex) -> base.none { it.first == cid && it.second == hex } }
                base + extra
            }
        // A lane PER RELAY: they used to be read one after another, so a relay that was away held back what the
        // others had. Within a relay a few circles are listed at once, and a few envelopes fetched at once: on a
        // slow link each is a round trip, and a day of posts was hundreds of them in single file.
        suspend fun readTarget(circleId: String, nodeHex: String, gets: Semaphore) {
            // S3-bucket relay: LIST + GET via the direct S3 FFI (store-and-forward poll).
            if (nodeHex.startsWith("s3:")) {
                val cfg = StorageStore.s3Config(appContext) ?: return
                val prefix = "haven/mailbox/$circleId/"
                val keys = runCatching { uniffi.haven_ffi.s3List(cfg, prefix) }.getOrNull() ?: return
                markRelaySeen(nodeHex)
                if (keys.isNotEmpty()) withContext(Dispatchers.Main) { relayActive.value = true }
                // Control-plane first (hello → relay → content) — LIST order is a store walk, and
                // without the sort a cold device buffers content ahead of the commit that opens it.
                // `__live__` keys are unclaimed call frames — never content; fed to receive() they
                // fail every poll forever, so they stay out of the batch entirely (iOS parity).
                for (s3key in keys.sortedBy { mailboxKeyRank(it) }) {
                    if (s3key.contains("/__live__/")) continue
                    if (!helloSlotIsMine(s3key)) continue   // another id's hello slot — skip before the GET
                    if (seenMailbox.contains(s3key)) continue
                    val env = runCatching { uniffi.haven_ffi.s3Get(cfg, s3key) }.getOrNull() ?: continue
                    ingest.withLock {
                        if (routeMailboxEntry(circleId, s3key, env)) { pendingSeenMarks.add(s3key); takenIn.add(s3key) }
                        showProgress()
                    }
                }
                return
            }
            val prefix = "haven/mailbox/$circleId/"
            val entry = relayEntries[nodeHex]
            val digestKey = "$nodeHex|$prefix"
            var keys: List<String>? = null
            var httpBase: String? = null
            var freshDigest: String? = null
            // DELTA-LIST FIRST over the relay's HTTP interface (iOS/desktop parity): echo the last digest and an
            // unchanged mailbox comes back as a bodiless 204, instead of the whole key set again. A relay holds
            // every envelope for 30 days, so one circle can list ~57,000 keys — downloading, parsing, sorting and
            // set-testing that on every poll was the whole cost of an idle device. A relay that doesn't speak the
            // header never answers 204 and never hands back a digest: today's behaviour.
            if (entry != null && entry.httpToken.isNotEmpty()) {
                val cached = synchronized(mailboxListDigests) { mailboxListDigests[digestKey] }
                for (base in httpUrlsFor(entry)) {
                    val r = relayHttpListDelta(base, entry.httpToken, prefix, cached)
                    if (r.isSuccess) {
                        val (listed, digest) = r.getOrThrow()
                        markRelaySeen(nodeHex)
                        httpBase = base
                        if (listed == null) { keys = emptyList(); break }   // 204: nothing changed since a COMPLETE pass
                        keys = listed
                        freshDigest = digest
                        Log.d(TAG, "mailbox http-list ${listed.size} keys circle=${circleId.take(12)} via $base")
                        break
                    }
                    if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "mailbox list"); break }
                    Log.d(TAG, "mailbox http-list failed via $base: ${r.exceptionOrNull()?.message}")
                    markHttpUrlBad(base)
                }
            }
            // The direct dial only when the web address gave nothing: it can take half a minute to fail, and it
            // used to run first, before every circle's list.
            val client = if (keys == null) relayClientFor(nodeHex) else null
            if (keys == null && client != null) {
                keys = runCatching { client.list(prefix) }.getOrNull()
                if (keys == null) relayFailed(nodeHex)
                else {
                    markRelayOk(nodeHex)
                    // We reached this relay over iroh but may hold no usable HTTP interface for
                    // it — exactly the state a restarted CLI relay (rotated free-tunnel URL)
                    // leaves every client in, where mailbox flows and MEDIA silently dies (the
                    // blob dial drops cross-NAT). Fetch its self-published interface and adopt +
                    // re-announce (guarded + throttled inside; no-op while HTTP works).
                    refreshRelayInterfaceIfNeeded(nodeHex)
                }
            }
            if (keys == null) return
            if (keys.isNotEmpty()) withContext(Dispatchers.Main) { relayActive.value = true }
            // Same shape as the S3 branch: skip unclaimed live-call frames, control-plane first,
            // and mark a content key seen ONLY once its envelope actually ingested. The unseen keys are picked
            // BEFORE the sort (the sort of a 57k list was most of the CPU), and one pass fetches at most
            // MAILBOX_PASS_CAP of them so a long backlog drains in bounded, marked-as-we-go passes instead of
            // one pass that, if it stalls or is killed, marks nothing (iOS mailboxFetchCap / desktop
            // MAX_FRESH_PER_PASS parity).
            val unseen = keys.asSequence()
                .filter { !it.contains("/__live__/") && helloSlotIsMine(it) && !seenMailbox.contains(it) }
                .sortedBy { mailboxKeyRank(it) }
                .toList()
            val batch = unseen.take(MAILBOX_PASS_CAP)
            var complete = unseen.size <= batch.size
            val base = httpBase
            fun relayGone(e: Throwable?) = e is java.io.IOException && e !is RelayForbidden && e !is RelayBusy &&
                e.message?.startsWith("http ") != true
            suspend fun fetch(key: String): Result<ByteArray?> =
                if (base != null) relayHttpGet(base, entry!!.httpToken, key)
                else runCatching { client!!.get(key) }
            // Control-plane first: a group is only fetched once everything ranked before it has been taken in.
            val groups = batch.groupBy { mailboxKeyRank(it) }.values.flatMap { it.chunked(MAILBOX_FETCH_AT_ONCE) }
            for (some in groups) {
                val got = coroutineScope {
                    some.map { key ->
                        async { key to if (takenIn.contains(key)) Result.success(null) else gets.withPermit { fetch(key) } }
                    }.awaitAll()
                }
                ingest.withLock {
                    for ((key, res) in got) {
                        val env = res.getOrNull()
                        if (takenIn.contains(key)) continue
                        if (env == null) { complete = false; continue }
                        if (routeMailboxEntry(circleId, key, env)) {
                            pendingSeenMarks.add(key); takenIn.add(key); mailboxPassProgress = true
                        } else complete = false   // held (e.g. a hello awaiting its slot): still owed a GET
                    }
                    showProgress()
                }
                // Not one of them got through: the signal is gone, and so would be the next two hundred requests.
                if (got.size > 1 && got.all { relayGone(it.second.exceptionOrNull()) }) { complete = false; break }
            }
            if (!complete) mailboxBacklogRemains = true
            // A digest may hide keys behind a 204, so it is committed ONLY when this listing was fully drained
            // (nothing failed, held or deferred) and only after the seen-marks below have flushed.
            else if (httpBase != null && freshDigest != null) pendingDigests.add(digestKey to freshDigest)
        }
        // On IO whoever asked: the requests block, and on a caller with one thread they would queue up again.
        withContext(Dispatchers.IO) {
            for ((nodeHex, targets) in relayTargets.groupBy({ it.second }, { it.first })) launch {
                val gets = Semaphore(MAILBOX_FETCH_AT_ONCE)
                val lists = Semaphore(MAILBOX_CIRCLES_AT_ONCE)
                for (circleId in targets) launch {
                    lists.withPermit {
                        // One relay's or circle's trouble is its own.
                        try { readTarget(circleId, nodeHex, gets) }
                        catch (e: kotlinx.coroutines.CancellationException) { throw e }
                        catch (e: Throwable) { Log.w(TAG, "mailbox circle=${circleId.take(12)}: ${e.message}") }
                    }
                }
            }
        }
        // HTTP live-lane call frames when iroh dial is down.
        if (pollLiveCallFrames()) {
            changed = true
            bumpActivity()
        }
        // Mesh: if we host a relay, pull from each adopted sibling so the mailbox self-replicates.
        meshSync()
        // Multi-device self-sync: converge this user's OWN devices (profile/settings/contacts/
        // blocked/circles) over the same relays. Has its own transport + in-flight guard, and a
        // refresh trigger (selfSyncDidApply) when a peer device's state arrives.
        // Deferred (like Apple's ThermalPolicy.skipSelfSync) during a call / Battery Saver / SEVERE+.
        if (!HeavyWorkMonitor.current.suspendHeavyIO) runCatching { SelfSyncCoordinator.sync(social) }
        // …and answer any of them asking for history or media keys. Its own loop: never holds the poll.
        HistoryHandoff.shared?.poke()
        // Persist whenever ANY receive ran — even a "nothing changed" pass may have buffered
        // envelopes into pending_epoch, and those buffers must survive process death.
        var saved = true
        if (receiveRan && !changed) saved = persist()
        if (changed) {
            QaPerf.noteInboundChange("mailbox ingested=${newlyIngested.size}")
            // Fan out friend content that only this device pulled from the mailbox.
            // Roster repeats are already on my other devices — never fan them out or push them.
            val fanOut = newlyIngested.filterNot { (_, env) -> RosterEcho.isRepeatRoster(env) }
            if (fanOut.isNotEmpty()) {
                liveDeliverManyToMyDevices(
                    Wire.EVENT,
                    fanOut.map { (cid, env) -> Wire.eventPayload(cid, env) },
                )
                if (NearbyTransport.active) {
                    for ((cid, env) in fanOut) {
                        NearbyTransport.broadcast(Wire.frame(Wire.EVENT, Wire.eventPayload(cid, env)))
                    }
                }
                // Multi-device: a silent content-available push carries each envelope to my OWN
                // other devices' tokens, so a pocketed sibling ingests without waiting out its
                // next mailbox poll (Apple PushManager.syncSelf parity).
                for ((_, env) in fanOut.take(3)) pushSyncSelf(env)
            }
            bumpActivity()   // a message arrived → keep sync tight while the conversation is live
            saved = persist()
            withContext(Dispatchers.Main) { feedVersion.value++ }
            requestMissingMedia()
            ActivityStore.poke(social)   // fresh rows for the bell without a per-envelope reduce
        }
        // Seen-marks STRICTLY AFTER whichever persist() above landed the engine state (iOS
        // parity). Marking inline put the seen file ahead of the engine save; a kill in that gap
        // durably marked keys whose events -- including friends' KEY COMMITS -- never landed, and
        // all content beneath the push layer went dark fleet-wide.
        // Not saved (a full disk, a key that can't be read): what this pass fetched is only in memory. Left
        // unmarked it is fetched again; marked, it would be gone at the next launch.
        if (!saved) { pendingSeenMarks.clear(); pendingDigests.clear() }
        // Drained, not iterated + cleared: two mailbox passes can overlap, and an add from one
        // during the other's flush threw ConcurrentModificationException (or was cleared unmarked).
        while (true) markMailboxSeen(pendingSeenMarks.poll() ?: break)
        // Digests last: a cached digest turns the next LIST into a 204, which is only safe once every key it
        // covered is durably marked seen.
        while (true) {
            val (k, d) = pendingDigests.poll() ?: break
            synchronized(mailboxListDigests) {
                mailboxListDigests[k] = d
                if (mailboxListDigests.size > 500) mailboxListDigests.clear()
            }
        }
        // A capped pass that moved something is followed by another at once; one that moved nothing (every
        // remaining key held or failing) is NOT — that would spin — and waits for the normal poll cadence.
        if (mailboxBacklogRemains && mailboxPassProgress) {
            mailboxBacklogRemains = false; mailboxPassProgress = false
            delay(250)
            pollMailboxQueued.set(true)
        } else { mailboxBacklogRemains = false; mailboxPassProgress = false }
    }

    private val pendingSeenMarks = java.util.concurrent.ConcurrentLinkedQueue<String>()
    private val pendingDigests = java.util.concurrent.ConcurrentLinkedQueue<Pair<String, String>>()
    @Volatile private var mailboxBacklogRemains = false
    @Volatile private var mailboxPassProgress = false
    private val MAILBOX_PASS_CAP = 200
    /** Envelopes fetched from one relay at once (desktop `MAILBOX_FETCH_AT_ONCE`). */
    private val MAILBOX_FETCH_AT_ONCE = 8
    private val MAILBOX_CIRCLES_AT_ONCE = 3

    // ---- Relay history resync ("Load history from your relays" — RelayHistory.kt) ----------------
    // The few HavenNet internals the deep relay pass needs. Nothing here fans out, pushes, uploads
    // or notifies: history that arrives this way is old news (Apple RelayHistoryResync parity).

    /** The engine, once booted (null before `start` finishes). */
    internal val historySocial: HavenSocial? get() = if (ready) social else null

    /** Where the resync's ingested-key journal lives (per app install; reset with the identity). */
    internal val historyJournalFile: File get() = File(appContext.filesDir, "haven_relay_history.journal")

    /** Every circle and DM thread the engine holds. */
    internal fun historyCircleIds(): List<String> =
        runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())

    /** The relays a circle is read from — its own + the default, minus S3 pseudo-nodes. */
    internal fun historyRelayNodes(circleId: String): List<String> =
        relaysFor(circleId).filter { !it.startsWith("s3:") }

    /** One relay's FULL listing of a circle's mailbox — no delta digest, no seen-set filter. null =
     *  the relay could not be listed (unreachable or refusing us). HTTP first (the cross-NAT path),
     *  then the iroh dial. */
    internal suspend fun historyList(circleId: String, nodeHex: String): List<String>? {
        val prefix = "haven/mailbox/$circleId/"
        val entry = relayEntries[nodeHex]
        if (entry != null && entry.httpToken.isNotEmpty()) {
            for (base in httpUrlsFor(entry)) {
                val r = relayHttpListDelta(base, entry.httpToken, prefix, digest = null)
                if (r.isSuccess) { markRelaySeen(nodeHex); return r.getOrNull()?.first ?: emptyList() }
                if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "history list"); return null }
                markHttpUrlBad(base)
            }
        }
        val client = relayClientFor(nodeHex) ?: return null
        val keys = runCatching { client.list(prefix) }.getOrNull()
        if (keys == null) { relayFailed(nodeHex); return null }
        markRelayOk(nodeHex)
        return keys
    }

    /** GET one mailbox key from one relay, ignoring the seen-set. */
    internal suspend fun historyGet(nodeHex: String, key: String): ByteArray? {
        val entry = relayEntries[nodeHex]
        if (entry != null && entry.httpToken.isNotEmpty()) {
            for (base in httpUrlsFor(entry)) {
                val r = relayHttpGet(base, entry.httpToken, key)
                if (r.isSuccess) return r.getOrNull()?.takeIf { it.isNotEmpty() }
                if (r.exceptionOrNull() is RelayForbidden) return null
                markHttpUrlBad(base)
            }
        }
        val client = relayClientFor(nodeHex) ?: return null
        return runCatching { client.get(key) }.getOrNull()?.takeIf { it.isNotEmpty() }
    }

    /** Save the engine NOW; the resync commits a batch's keys only once this returns true. */
    internal fun historySave(): Boolean {
        val startedAtMs = System.currentTimeMillis()
        return runCatching { stateStore.save { social.exportState() } }
            .onSuccess { QaPerf.notePersistExport(startedAtMs) }
            .onFailure { Log.e(TAG, "relay history: persist failed", it) }
            .isSuccess
    }

    /** Record keys the resync processed in the ordinary mailbox seen-set (after [historySave]). */
    internal fun historyMarkSeen(keys: List<String>) { for (k in keys) markMailboxSeen(k) }

    /** Events landed: repaint once (no fan-out, no banners). */
    internal suspend fun historyLanded() {
        withContext(Dispatchers.Main) { feedVersion.value++ }
        ActivityStore.poke(social)
    }

    /** Relay-first fetch of one media ref (the same path a missing-media restore takes). */
    internal suspend fun historyFetchMedia(circleId: String, ref: String): Boolean {
        if (LocalMedia.has(ref)) return true
        val got = fetchAndAccept(circleId, ref)
        if (got) {
            mediaArrived(ref)
            withContext(Dispatchers.Main) { feedVersion.value++ }
        }
        return got
    }

    // ---- Cross-device media bytes (frame 3 request / frame 5 sealed chunks), like iOS ----

    // 32KB chunks transmit reliably over a slow BLE-only nearby link (larger frames overflowed the
    // reliable-send buffer and were silently dropped, so own-device media never arrived). iOS parity.
    private val mediaChunkSize = 32 * 1024

    /** A transfer in progress. Chunks live POSITIONALLY in [part] (seek to index × chunkSize), never
     *  in RAM: the old HashMap<Int, ByteArray> cost ~3× the media size to finish and had an OOM guard
     *  that SILENTLY DROPPED anything over a quarter of the heap, so a big video on a small phone
     *  could never arrive at all. [got] is the bitmap of what's landed, mirrored to [ReassemblyStore]
     *  so a 99%-complete transfer resumes after a restart instead of going back to chunk 0. */
    private class IncomingMedia(val part: java.io.File, val total: Int) { val got = HashSet<Int>() }

    /** Reassembly state, GUARDED BY [incomingLock]. Inbound frames are handled on Dispatchers.IO, so
     *  several threads touch this at once; the neighbouring maps here predate that realization and are
     *  still bare (see the note in [shouldServeNearby]). */
    private val incomingMedia = HashMap<String, IncomingMedia>()
    private val incomingLock = Any()
    /** Refs with a frame-33 fallback timer already armed — one per ref, never one per inbound request,
     *  so a peer cannot make us spawn coroutines. Guarded by [incomingLock]. */
    private val resumeFallbackPending = HashSet<String>()
    private val requestedRefs = SharedCollections.set()
    private val mediaReqAt = SharedCollections.map<Long>()   // ref -> last direct-request ms (5-min throttle)
    private val servedAt = SharedCollections.map<Long>()      // ref -> last nearby-serve ms (25s rate-limit)
    private val pushedNearby = SharedCollections.set()        // refs already pushed to nearby siblings this session

    private fun mediaKey(ref: String) = HavenKeys.mediaKey(ref)
    // Chunks live in a SIBLING dir "<ref>.p/", not nested under the manifest key "haven/media/<ref>":
    // a disk relay maps each key segment to a directory, so "<ref>/<i>" would force "<ref>" to be both a
    // manifest FILE and a chunk DIRECTORY (a collision that fails the manifest write). "<ref>.p" is distinct.
    private fun mediaChunkKey(ref: String, i: Int) = HavenKeys.mediaChunkKey(ref, i)
    // Scope marker (core blobstore `media_scope_key`): written to a relay BEFORE the blob, it scopes
    // the ref to the circle it was posted in, so relay mesh replication carries it only to relays that
    // serve that circle — never to a friend's relay that merely shares some OTHER circle with us. A
    // relay that doesn't serve the circle refuses the marker (403); it is then no destination for this
    // circle's media. Blob keys are unchanged, so readers (and older clients/relays) are unaffected.
    private fun mediaScopeKey(ref: String, circleId: String) = HavenKeys.mediaScopeKey(ref, circleId)
    private val mediaScopeBody = "1".toByteArray()
    /** "<node>|<circle>" -> until-ms: this relay refused to scope media into this circle (it doesn't
     *  serve it), so it is skipped as an upload destination for the circle for a while. */
    private val scopeRefusedUntil = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private fun scopeRefused(nodeHex: String, circleId: String): Boolean =
        (scopeRefusedUntil["$nodeHex|$circleId"] ?: 0L) > System.currentTimeMillis()
    private fun noteScopeRefused(nodeHex: String, circleId: String, own: Boolean) {
        if (own) { noteRefused(nodeHex, "media scope"); return }   // one of the circle's own relays: enrollment lag
        scopeRefusedUntil["$nodeHex|$circleId"] = System.currentTimeMillis() + 30 * 60_000L
        Log.i("MediaSync", "relay ${nodeHex.take(8)} doesn't serve ${circleId.take(12)} — not a media destination for it")
    }

    // ---- Chunked media transfer (large-blob fix) -----------------------------------------------
    // A relay/S3 blob is capped at MAX_BLOB = 256 MB (core/haven-net). Large sealed videos (600 MB+)
    // stored as ONE blob under "haven/media/<ref>" exceed that → a GET truncates and the receiver can't
    // play them (photos, ~5 MB, worked). Fix: slice the SEALED bytes into 8 MB chunks under
    // "haven/media/<ref>/<i>" and store a tiny manifest under "haven/media/<ref>". Download fetches
    // chunks IN ORDER and appends to a temp file on disk (streaming — never the whole blob in RAM).
    // Small media (<= one chunk) stays a single sealed blob (no manifest) for back-compat. The format is
    // BYTE-IDENTICAL to iOS/macOS + desktop (same 8 MB size, key scheme, and manifest bytes).
    private val mediaChunkBytes = MediaUploadPlan.CHUNK_BYTES   // 8 MB — under MAX_BLOB, memory-safe
    // 9-byte ASCII magic marking a manifest. A sealed envelope is JSON starting with '{', so no collision.
    private val manifestMagic = HavenKeys.manifestMagic

    private fun makeManifest(sizes: List<Int>): ByteArray = HavenKeys.makeManifest(sizes)
    /**
     * True when a destination holds a COMPLETE copy of [ref] — every chunk, not merely the manifest.
     *
     * A probe that asks only "is `haven/media/<ref>` there?" cannot tell a finished upload from a
     * manifest stranded over a partial chunk set, and answering yes to the second is PERMANENT: the
     * ref goes into the backup ledger ([markBackedUp]), no later pass revisits it, and the missing
     * windows are never sent again. Readers then stall on the same absent chunk on every retry until
     * the post gives up as "no longer available", while this device goes on showing it as safely
     * backed up. Field case (Apple, 2026-08-07): a 5-chunk video whose relay copy held chunks 0–2,
     * stuck for days with the original sitting on the author's other device.
     *
     * [head] is whatever the destination returned for the manifest key; null = it holds nothing. A
     * non-manifest head means a small unchunked blob, whose presence IS completeness.
     *
     * Otherwise probe the LAST window only. An upload that dies partway leaves a TAIL of missing
     * chunks, so one probe catches that whole class at O(1) instead of N round-trips against a
     * 137-window video. Mirror of iOS `SharedStore.holdsCompleteBlob`; the relay-side guarantee that
     * mesh replication never CREATES a mid-blob hole lives in `haven-net::pull_missing_from_peer`.
     */
    private suspend fun holdsCompleteBlob(ref: String, head: ByteArray?, has: suspend (String) -> Boolean): Boolean {
        if (head == null) return false
        val chunks = parseManifest(head) ?: return true
        for (i in 0 until chunks) if (!has(mediaChunkKey(ref, i))) return false
        return true
    }

    /** Is this device's own copy of [ref] one that is stored in windows? Judged with a margin:
     *  sealing adds a little, and a "yes" that is wrong costs one small read. */
    private fun ownCopyIsChunked(ref: String): Boolean = LocalMedia.sizeOf(ref) > mediaChunkBytes - 256 * 1024

    /** If [blob] is a chunk manifest, return its chunk count; else null (legacy/small single blob). */
    private fun parseManifest(blob: ByteArray): Int? = HavenKeys.parseManifest(blob)

    // ---- Serial media-transfer queue (OOM guard) ------------------------------------------------
    // Backups (uploadMedia) and relay restores (fetchMediaFromRelay) each load a FULL media blob
    // into memory (sealed bytes; backup also seals a copy → ~2×). These used to be fired one
    // coroutine PER media ref (restore: requestMissingMedia) and from many concurrent backfill sites
    // (backup), so once a device held a lot of media — own-device media sync now backfills the whole
    // library — HUNDREDS of full blobs loaded into RAM at once. On iOS that hit ~3.4 GB → jetsam; on
    // the far-smaller-RAM Android targets it OOM-crashes worse. Route EVERY media transfer through a
    // single serial consumer so peak memory is ~one blob, not the whole library. Mirrors iOS
    // SharedStore.MediaBackupQueue (enqueue(ref, circleId); one drain loop runs them one at a time).
    private sealed class MediaJob(val ref: String, val circleId: String) {
        /** [priority] = a just-authored event's media (drained ahead of any backfill backlog);
         *  [atMs] = when it was enqueued, so a landed PRIORITY blob that is still fresh announces
         *  itself to the circle (frame 32) instead of waiting out everyone's missing-media sweep. */
        class Backup(ref: String, circleId: String, val force: Boolean = false,
                     val priority: Boolean = false, val atMs: Long = 0L,
                     /** The carrying post/comment is mine (null = unknown) — [MediaHolding.isBackgroundMirror]. */
                     val mine: Boolean? = null,
                     /** Tries that came to nothing ([QuickSend.retryMs]). */
                     val failed: Int = 0) : MediaJob(ref, circleId)
        /** [onMiss] runs when no relay could supply the blob — the requester's direct peer ask,
         *  now strictly AFTER the relay (it used to go out alongside it, so every holder streamed
         *  bytes the relay was about to deliver). */
        class Restore(ref: String, circleId: String, val onMiss: (() -> Unit)? = null) : MediaJob(ref, circleId)
    }
    // UPLOADS AND DOWNLOADS HAVE THEIR OWN LINES. They shared one, worked off one file at a time, so a
    // friend's photo waited for this phone's own video to go up, for every older file before it, and for
    // whichever file the relay never answered: "nothing ever loads", while an iPhone beside it was fine.
    private val uploads = MediaLanes<MediaJob.Backup>()
    private val downloads = MediaLanes<MediaJob.Restore>()
    private val mediaQueueLock = Any()
    @Volatile private var mediaQueueStarted = false
    /** Downloads at once. A piece is at most 8 MB in memory, so a phone with a small heap runs fewer. */
    private val roomForMedia = Runtime.getRuntime().maxMemory() > 200L * 1024 * 1024
    /** Kept for what is on screen or just arrived; a big old video can never take these. */
    private val DOWNLOADS_AHEAD = if (roomForMedia) 4 else 2
    private val DOWNLOADS_ANY = if (roomForMedia) 2 else 1
    /** Refs whose last upload pass reached no relay (Apple `MediaBackupBackoff.isStalled`): a peer
     *  asking for one is served directly instead of being told to wait for it. */
    private val stalledBackups: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    /** Start the coroutines that move media: one for uploads, several for downloads. */
    private fun ensureMediaQueueDraining() {
        if (mediaQueueStarted) return
        synchronized(mediaQueueLock) {
            if (mediaQueueStarted) return
            mediaQueueStarted = true
        }
        // One upload at a time: peak memory is a single media file, not the library.
        scope.launch { workOff(uploads, MediaLanes.Lane.BACKLOG) { runUpload(it.job) } }
        repeat(DOWNLOADS_AHEAD) { scope.launch { workOff(downloads, MediaLanes.Lane.PRIORITY) { runDownload(it.job, it.lane) } } }
        repeat(DOWNLOADS_ANY) { scope.launch { workOff(downloads, MediaLanes.Lane.BACKLOG) { runDownload(it.job, it.lane) } } }
    }

    private suspend fun <T> workOff(lanes: MediaLanes<T>, lowest: MediaLanes.Lane, run: suspend (MediaLanes.Taken<T>) -> Unit) {
        while (true) {
            val next = lanes.take(lowest)
            try { run(next) }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Throwable) { Log.w("MediaSync", "media transfer: ${e.message}") }
            finally { lanes.done(next.key) }
        }
    }

    private suspend fun runUpload(job: MediaJob.Backup) {
        // HEAVY-I/O GATE (HeavyWorkPolicy.backupAllowed): CRITICAL thermal holds the whole
        // queue; during a call / Battery Saver / SEVERE only just-authored uploads proceed —
        // they are what spares every future peer serve. A skipped backfill job stays in the
        // durable pending set, and the gate lifting re-offers it (heavyWorkLifted →
        // drainPersistedBackups).
        while (HeavyWorkMonitor.refresh().pauseEverything) delay(15_000)
        // MIRRORING (media this device is not the only safe holder of: a friend's, or my own
        // already on a relay — a history recovery) is background work and also waits at FAIR.
        // rc.3 field report: a warm phone kept re-mirroring a just-recovered history.
        if (!job.force &&
            !HeavyWorkPolicy.backupAllowed(job.priority, HeavyWorkMonitor.current,
                mirror = MediaHolding.isBackgroundMirror(job.mine, isBackedUpRemote(job.ref)))) return
        // Retry-until-confirmed: only DROP the durable pending entry once the blob has
        // actually landed on a relay. A failed pass leaves it persisted, so the next
        // start / background sync / 2-min backfill retries it — the media reaches a
        // relay even if the app was killed the instant after the post was made.
        val fresh = job.priority && !job.force
        val landed = uploadMedia(job.circleId, job.ref, job.force,
            deferMirrorWhenWarm = !job.priority, quick = fresh)
        // Just posted: again in seconds. It waited for the next look at everything unsent, up to two minutes later.
        val age = System.currentTimeMillis() - job.atMs
        if (!landed && fresh && job.atMs > 0 && age < QuickSend.TRY_FOR_MS && hasMailbox(job.circleId)) scope.launch {
            delay(QuickSend.retryMs(job.failed))
            if (!stillToUpload(job)) return@launch   // it landed meanwhile, or its post was taken back
            uploads.offer(backupKey(job), MediaLanes.Lane.PRIORITY,
                MediaJob.Backup(job.ref, job.circleId, priority = true, atMs = job.atMs, mine = job.mine, failed = job.failed + 1))
        }
        if (landed) stalledBackups.remove(job.ref)
        else {
            if (stalledBackups.size > 2000) stalledBackups.clear()
            stalledBackups.add(job.ref)
        }
        if (landed) mediaBackupLanded(job.ref, job.circleId)   // peers told to wait for it
        // Any landing may be what a held post waits for: a backfill, restart or
        // promoted job as much as a fresh one, however long it took.
        if (landed) runCatching { releaseWatchablePosts() }
        // A held post's upload that landed only on my own relay is not done:
        // keep it persisted so a restart offers it again.
        if (landed && !job.force && !(HeldPostStore.holdsRef(job.ref) &&
                LocalMedia.isVideo(job.ref) && !isBackedUpRemote(job.ref))) {
            clearPendingBackup(job.ref, job.circleId)
            // A FRESH post's blob just landed on a relay — tell the circle so their
            // devices prefetch NOW instead of on their next missing-media sweep
            // (frame 32; Apple MediaBackupQueue drain parity).
            // Never for a post friends have not been sent.
            if (job.priority && job.atMs > 0 && !HeldPostStore.holdsRef(job.ref) &&
                System.currentTimeMillis() - job.atMs < 600_000) {
                announceMediaLanded(job.ref, job.circleId)
            }
        }
    }

    private suspend fun runDownload(job: MediaJob.Restore, lane: MediaLanes.Lane) {
        while (HeavyWorkMonitor.refresh().pauseEverything) delay(3_000)
        // A relay REFUSED us rather than lacking the blob: publish our device roster
        // to it and try once more. Without this the fetch degrades to a peer ask that
        // only works while the author happens to be online — which is exactly how
        // media a few days old became permanently unreachable while fresh media
        // (author still around) looked fine.
        restoreInFlight.add(job.ref)
        val got = try {
            fetchAndAccept(job.circleId, job.ref)
        } finally { restoreInFlight.remove(job.ref) }
        if (got) {
            unreachableRetries.remove(job.ref)
            QaStats.bump("received_via_relay")
            mediaArrived(job.ref)
            withContext(Dispatchers.Main) { feedVersion.value++ }
        } else if (!LocalMedia.has(job.ref)) {
            job.onMiss?.invoke()
            scheduleUnreachableRetry(job.circleId, job.ref, lane)
        }
    }

    /** A download nobody is waiting for lets the ones somebody is waiting for have the link, piece by piece.
     *  Bounded, so a long evening of scrolling only slows it down. */
    private suspend fun giveWayToWatched(circleId: String, ref: String) {
        val key = restoreKey(ref, circleId)
        val until = System.currentTimeMillis() + 10_000
        while (downloads.somethingAheadOf(key) && System.currentTimeMillis() < until) delay(100)
    }

    /** A relay restore that missed only because no relay could be REACHED is looked at again once the parked
     *  front door is forgiven, instead of waiting for the next sweep (minutes later; the full-guest e2e of
     *  2026-12-18 saw a video stay "waiting for the sender" for 4 minutes while a surviving relay was fine). */
    private fun scheduleUnreachableRetry(circleId: String, ref: String, lane: MediaLanes.Lane) {
        val onlyUnreachable = fetchUnreachable.remove(ref) && !fetchRealMiss.remove(ref)
        fetchRealMiss.remove(ref)
        val prior = unreachableRetries[ref] ?: 0
        val delayMs = NoRelayMediaPolicy.unreachableRetryDelayMs(onlyUnreachable, prior) ?: return
        unreachableRetries[ref] = prior + 1
        if (unreachableRetries.size > 2000) unreachableRetries.clear()
        Log.i("MediaSync", "fetch ${ref.take(10)}: only unreachable relays — trying again in ${delayMs / 1000}s (${prior + 1} of ${NoRelayMediaPolicy.MAX_UNREACHABLE_RETRIES})")
        scope.launch {
            delay(delayMs)
            if (!LocalMedia.has(ref)) enqueueRestore(circleId, ref, lane)
        }
    }

    private fun backupKey(job: MediaJob.Backup) = (if (job.force) "BF|" else "B|") + job.ref + "|" + job.circleId
    private fun restoreKey(ref: String, circleId: String) = "R|$ref|$circleId"

    /** May [ref] leave this device over the current link? Only satellite-safe media while ULTRA. */
    private fun linkMayMove(ref: String): Boolean = HeavyWorkPolicy.mayMoveOverLink(
        ultraConstrained = LowDataMonitor.effective.value == uniffi.haven_ffi.LinkConstraint.ULTRA,
        satelliteSafe = LocalMedia.maySendOnUltraConstrained(ref),
    )

    /** Enqueue a media blob to mirror to the circle's relays — serialized (one in RAM at a time).
     *  [force] = the 1.0.8 recovery overwrite (bypass the "already held?" probe + ledger).
     *  [priority] = just-authored media — rides the fast lane ahead of any backfill backlog and
     *  announces itself to the circle the moment it lands (frame 32). */
    private fun enqueueBackup(circleId: String, ref: String, force: Boolean = false, priority: Boolean = false,
                              mine: Boolean? = if (priority) true else null) {
        if (LocalMedia.isSynthetic(ref)) return   // geo: pins et al. carry no bytes — never relay-storable
        // Record the job DURABLY before the in-memory Channel enqueue, so a story's blob still reaches a
        // relay even if the app is killed the instant after posting. The Channel (mediaQueue) is
        // in-memory only; without this persisted list, a backup enqueued but not yet drained was lost on
        // app kill and — since posting a story and immediately locking the phone is the whole point of a
        // story — the envelope reached the relay (viewers saw the story) but the blob never did. The
        // recovery-overwrite path (force) isn't persisted here: it has its own sticky latch
        // (mediaResealRefs) and must not resurrect across launches once done.
        if (!force) addPendingBackup(ref, circleId)
        // ULTRA-CONSTRAINED LINK: previews only (docs/PREVIEW-TIER-DESIGN.md §4.1).
        //
        // A ~6 KB preview is the one media that can cross a satellite bearer; the optimized copy and
        // the original cannot, and attempting them would spend the whole pass failing. Safe to return
        // here because the job was just PERSISTED above — it is deferred, not dropped, and
        // drainPersistedBackups re-offers it when the link improves (LowDataMonitor fires that on
        // the transition). `force` jobs are exempt: they are not persisted, so skipping would lose
        // them. Mirrors iOS MediaBackupQueue.drain.
        if (!force &&
            LowDataMonitor.effective.value == uniffi.haven_ffi.LinkConstraint.ULTRA &&
            !LocalMedia.maySendOnUltraConstrained(ref)
        ) return
        val job = MediaJob.Backup(ref, circleId, force, priority,
            atMs = if (priority) System.currentTimeMillis() else 0L, mine = mine)
        ensureMediaQueueDraining()
        uploads.offer(backupKey(job), if (priority) MediaLanes.Lane.PRIORITY else MediaLanes.Lane.BACKLOG, job)
    }

    private fun enqueueRestore(circleId: String, ref: String, priority: Boolean, onMiss: (() -> Unit)? = null) =
        enqueueRestore(circleId, ref, if (priority) MediaLanes.Lane.PRIORITY else MediaLanes.Lane.BACKLOG, onMiss)

    /** Enqueue a missing media blob to fetch from the circle's relays. Asked for again further up the line
     *  (it came on screen), it moves up. */
    private fun enqueueRestore(circleId: String, ref: String, lane: MediaLanes.Lane = MediaLanes.Lane.BACKLOG, onMiss: (() -> Unit)? = null) {
        if (LocalMedia.isSynthetic(ref)) return   // geo: pins et al. carry no bytes — nothing to fetch
        val job = MediaJob.Restore(ref, circleId, onMiss)
        ensureMediaQueueDraining()
        // PRIORITY = fresh media + the newest posts' thumbs (see [MediaRestorePlan]).
        downloads.offer(restoreKey(ref, circleId), lane, job)
    }

    /**
     * A peer is waiting on [ref] (we answered its direct ask with "it'll be on the relay" instead of
     * streaming it): put its pending backfill upload on the PRIORITY lane.
     */
    private fun promoteBackup(ref: String) {
        ensurePendingBackups()
        val key = synchronized(pendingBackupsLock) { pendingBackups.firstOrNull { it.substringBeforeLast('|') == ref } } ?: return
        val cid = key.substringAfterLast('|')
        ensureMediaQueueDraining()
        val job = MediaJob.Backup(ref, cid, priority = true)
        uploads.offer(backupKey(job), MediaLanes.Lane.PRIORITY, job)
    }

    // ---- Durable media-backup queue -------------------------------------------------------------
    // The in-memory Channel (mediaQueue) above serializes uploads for the OOM guard, but it does NOT
    // survive the process. This set persists the "still needs to reach a relay" jobs to
    // SharedPreferences so a blob mid-upload when the app was killed is retried on the next start /
    // background sync, and a failed upload is retried rather than dropped (a job is cleared ONLY once
    // uploadMedia confirms it landed on a relay). Keyed "ref|cid". Mirrors iOS SharedStore.
    // MediaBackupQueue (persisted queue + drainPersisted + retry-until-confirmed).
    private val pendingBackups = LinkedHashSet<String>()
    private var pendingBackupsLoaded = false
    private val pendingBackupsLock = Any()
    private fun pbKey(ref: String, cid: String) = "$ref|$cid"
    private fun pendingBackupPrefs() = appContext.getSharedPreferences("haven.mediabackup.queue", Context.MODE_PRIVATE)
    private fun ensurePendingBackups() {
        if (pendingBackupsLoaded) return
        synchronized(pendingBackupsLock) {
            if (pendingBackupsLoaded) return
            runCatching { pendingBackups.addAll(pendingBackupPrefs().getStringSet("pending", emptySet()) ?: emptySet()) }
            pendingBackupsLoaded = true
        }
    }
    private val pendingBackupSaves = WriteCoalescer(30_000L)
    private fun savePendingBackupsLocked() {
        runCatching { pendingBackupPrefs().edit().putStringSet("pending", HashSet(pendingBackups)).apply() }
    }
    private fun addPendingBackup(ref: String, cid: String) {
        ensurePendingBackups()
        synchronized(pendingBackupsLock) {
            if (pendingBackups.add(pbKey(ref, cid))) {
                while (pendingBackups.size > 10_000) { val it = pendingBackups.iterator(); it.next(); it.remove() }
                savePendingBackupsLocked()
            }
        }
    }
    private fun clearPendingBackup(ref: String, cid: String) {
        ensurePendingBackups()
        val removed = synchronized(pendingBackupsLock) { pendingBackups.remove(pbKey(ref, cid)) }
        // An ADD is written at once (it is the crash-durable promise to upload). A removal may lag:
        // a finished item still on disk after a crash is just re-checked — the upload is idempotent.
        if (removed) coalescedWrite(pendingBackupSaves) { synchronized(pendingBackupsLock) { savePendingBackupsLocked() } }
        authoredMediaLanded(ref, cid)
    }

    /** The circle a persisted (queued / in-flight) relay upload of [ref] is headed for. */
    private fun pendingBackupCircle(ref: String): String? {
        ensurePendingBackups()
        return synchronized(pendingBackupsLock) {
            pendingBackups.firstOrNull { it.substringBeforeLast('|') == ref }?.substringAfterLast('|')
        }
    }

    /** Whether a specific blob is still waiting to reach a relay — drives the per-post upload indicator. */
    fun hasPendingBackup(ref: String): Boolean {
        ensurePendingBackups()
        return synchronized(pendingBackupsLock) { pendingBackups.any { it.substringBeforeLast('|') == ref } }
    }

    private fun stillToUpload(job: MediaJob.Backup): Boolean {
        ensurePendingBackups()
        return synchronized(pendingBackupsLock) { pbKey(job.ref, job.circleId) in pendingBackups }
    }

    /** Re-enqueue every backup persisted from a prior session — called on start and from the background
     *  SyncWorker so media that was mid-upload when the app was killed still reaches a relay. Idempotent:
     *  offerMediaJob de-dups, and uploadMedia skips anything the ledger already confirms. */
    fun drainPersistedBackups() {
        // haven_no_net: the queue is persisted, so refusing only defers the work to a run that can
        // actually deliver it — nothing is dropped.
        if (HavenOffline.enabled) return
        ensurePendingBackups()
        val jobs = synchronized(pendingBackupsLock) { pendingBackups.toList() }
        for (k in jobs) {
            val ref = k.substringBeforeLast('|'); val cid = k.substringAfterLast('|')
            if (ref.isNotEmpty() && cid.isNotEmpty()) enqueueBackup(cid, ref)
        }
    }

    /** True once a blob is confirmed on at least one relay/S3 destination (any dest — the post
     *  indicator only cares THAT it durably landed, not where). Public accessor over the backup ledger,
     *  mirroring iOS MediaBackupLedger.hasAny. */
    fun isMediaBackedUpAny(ref: String): Boolean {
        ensureLedger()
        return backedUp.any { it.substringAfterLast('|') == ref }
    }

    /** The node id of the relay THIS device is hosting in-process, or "" when we host none. */
    fun ownHostedRelayHex(): String = runCatching { relayHost?.nodeIdHex() }.getOrNull().orEmpty()

    /**
     * Confirmed somewhere a DIFFERENT DEVICE can read it — what "backed up" should have meant.
     *
     * [isMediaBackedUpAny] counts our own in-process relay, and writing to that is a LOCAL FILE COPY:
     * it never crosses the network and cannot fail. So a post whose media only ever reached this
     * device's own relay showed a confident "backed up" tick while no one else could fetch it — a
     * user watching checked icons on every post while their friends saw nothing. An indicator that
     * cannot distinguish "safe" from "only I have it" is worse than none: it is why the failure went
     * unnoticed for hours.
     *
     * Our own relay is excluded even though it MAY be reachable by others (LAN, or a public URL),
     * because we cannot tell from here — and the honest failure is to under-claim, not over-claim.
     * iOS `MediaBackupLedger.hasAnyRemote` parity.
     */
    fun isMediaBackedUpRemote(ref: String, ownRelayHex: String): Boolean {
        ensureLedger()
        return backedUp.any { it.substringAfterLast('|') == ref && it.substringBeforeLast('|') != ownRelayHex }
    }

    /** Whether a circle has any relay (or S3) to back media up to — the gate for showing the indicator. */
    fun circleHasRelay(circleId: String): Boolean = mediaRelaysFor(circleId).isNotEmpty()

    /** Every destination confirmed to hold [ref]. iOS `MediaBackupLedger.destinations` parity. */
    fun mediaBackupDestinations(ref: String): List<String> {
        ensureLedger()
        return backedUp.filter { it.substringAfterLast('|') == ref }
            .map { it.substringBeforeLast('|') }
            .distinct()
    }

    /** The relays this circle publishes to — the other half of the which-relays-hold-this answer.
     *  A circle relay holding NOTHING is the case you most need to see, and a list of confirmations
     *  alone can never show it. */
    fun circleRelayHexes(circleId: String): List<String> = mediaRelaysFor(circleId)

    /** A relay's friendly name, or "" when this device holds no entry for it. */
    fun relayName(hex: String): String = relayEntries[hex]?.name.orEmpty()

    // ---- Media GC (purge-linked deletion + orphan sweep) -------------------------------------
    // `feed()` only HIDES expired posts; `purgeExpired` really drops the events and returns their
    // media refs so the blobs (sealed store + decrypted playback caches) finally leave disk too.
    // Deletion is gated on an in-use check — the same photo may ride another live post (any circle,
    // DMs included), a comment, or a scheduled send, and those keep their bytes.

    /** Circles already purged this app session (purging is idempotent; once per session is plenty). */
    private val purgedMediaCircles = mutableSetOf<String>()

    /** Really delete expired content for a circle and GC the blobs the purge orphaned. Call from the
     *  feed/messages display paths — throttled to once per circle per app session so recompositions
     *  never re-run engine purges. */
    fun maybePurgeExpiredMedia(circleId: String) {
        if (!ready) return
        synchronized(purgedMediaCircles) { if (!purgedMediaCircles.add(circleId)) return }
        scope.launch {
            val purged = runCatching {
                social.purgeExpired(circleId, CircleSettings.retentionSecs(circleId), nowMs())
            }.getOrDefault(emptyList())
            if (purged.isEmpty()) return@launch
            // Persist FIRST: once the blobs are gone, the purged events must not resurrect from a
            // stale state file and re-request their (now deleted) media forever.
            persist()
            // Built AFTER the purge, so this circle's dropped events no longer count as users.
            val inUse = mediaInUseKeys()
            var freed = 0L
            for (ref in purged) {
                if (LocalMedia.isSynthetic(ref)) continue
                if (LocalMedia.normalizedKeys(ref).none { it in inUse }) freed += LocalMedia.delete(ref)
            }
            if (freed > 0) Log.i("MediaGC", "purge $circleId: freed ${freed}B")
        }
    }

    /** Every on-disk key a live event still references: every circle's feed (retention null —
     *  expired-but-unpurged events keep their bytes until purged) + every comment + scheduled sends.
     *  Blocking (feed() re-opens every envelope) — call off the main thread. */
    private fun mediaInUseKeys(failed: () -> Unit = {}): Set<String> {
        val keys = HashSet<String>()
        fun add(r: String) { if (!LocalMedia.isSynthetic(r)) keys.addAll(LocalMedia.normalizedKeys(r)) }
        for (c in runCatching { social.circles() }.onFailure { failed() }.getOrDefault(emptyList())) {
            val feed = runCatching { social.feed(c.id, nowMs(), null) }.onFailure { failed() }.getOrDefault(emptyList())
            for (item in feed) {
                item.media.forEach(::add)
                item.comments.forEach { cm -> cm.media.forEach(::add) }
            }
        }
        // Custom emoji pictures and GIF reactions: people see them, no post names them.
        runCatching { social.emojiMediaRefs() }.onFailure { failed() }.getOrDefault(emptyList()).forEach(::add)
        ScheduledStore.items.forEach { it.media.forEach(::add) }
        PostOutbox.refs.forEach(::add)
        // Device-pinned blobs are cleanup-exempt regardless of referencedness — union their on-disk
        // keys so the orphan sweep + purge GC never delete a "kept" blob. MUST stay in lockstep with
        // the limit-sweep skip-set in enforceLocalLimits (both take PinnedMediaStore.inUseKeys()).
        keys.addAll(PinnedMediaStore.inUseKeys())
        return keys
    }

    /** Delete every stored blob no event anywhere references (Settings' "Clean up unused media" and
     *  the weekly sweep). Blocking — call off the main thread. Returns (bytesFreed, filesRemoved). */
    fun cleanupUnusedMedia(unasked: Boolean = false): Pair<Long, Int> {
        if (!ready) return 0L to 0
        var unknown = false
        val keep = mediaInUseKeys { unknown = true }
        // A feed that could not be read names nothing: its media would all look unused.
        if (unknown) return 0L to 0
        if (unasked) {
            val (orphans, stored) = LocalMedia.orphanCount(keep)
            // While an earlier history can still be brought back, its photos count as wanted too.
            if (orphans > 0 && (historyMissing() || historyCopyKeptAt() != null || (orphans >= 10 && orphans * 4 > stored))) {
                Log.w("MediaGC", "kept $orphans of $stored files that no post names (history missing: ${historyMissing()})")
                return 0L to 0
            }
        }
        // Expire abandoned partials FIRST (24h of no progress, part file included) so the sweep sees
        // them as plain orphans, then spare the ones still live — a 99%-complete download waiting for
        // its last chunk is not leaked scratch, and deleting it is what made large media restart forever.
        runCatching { ReassemblyStore.prune() }
        val result = LocalMedia.sweepOrphans(
            keep,
            liveParts = runCatching { ReassemblyStore.liveParts() }.getOrDefault(emptyMap()),
        )
        if (!unasked && historyMissing()) gcPrefs.edit().remove(HISTORY_MISSING).apply()   // asked for: housekeeping is theirs again
        if (result.second > 0) Log.i("MediaGC", "sweep: freed ${result.first}B across ${result.second} files")
        return result
    }

    private val gcPrefs get() = appContext.getSharedPreferences("haven.mediagc", Context.MODE_PRIVATE)
    @Volatile private var weeklySweepInFlight = false

    /** Run the orphan sweep at most once a week (persisted stamp), piggybacked on the sync loop. */
    private fun maybeWeeklyMediaSweep() {
        if (!ready || weeklySweepInFlight) return
        val last = gcPrefs.getLong("lastSweep", 0L)
        if (System.currentTimeMillis() - last < 7L * 24 * 3600 * 1000) return
        weeklySweepInFlight = true
        scope.launch {
            runCatching { cleanupUnusedMedia(unasked = true) }
            gcPrefs.edit().putLong("lastSweep", System.currentTimeMillis()).apply()
            weeklySweepInFlight = false
        }
    }

    // ---- Storage management: size-sorted inventory, device pins, local caps, on-demand refetch ----
    // Mirrors iOS FeedStore.mediaInventory / deleteSelectedMedia / enforceLocalLimits / downloadEvicted.

    /** One row of the "Manage media" screen: a stored blob, its size, and the post/DM/comment it
     *  belongs to (best-effort). [orphan] = no live event references it (free to delete). [pinned] =
     *  kept on this device, shown ineligible for cleanup. [circleId] backs the thumbnail decrypt. */
    data class MediaInventoryRow(
        val key: String,          // on-disk storage key — the delete/pin/thumbnail arg (a real ref or bare hash)
        val bytes: Long,
        val mtimeMs: Long,
        val isVideo: Boolean,
        val isAudio: Boolean,
        val circleId: String?,
        val circleName: String,
        val snippet: String?,
        val orphan: Boolean,
        val pinned: Boolean,
    )

    /** Every stored media blob, joined to the post/DM/comment that references it (best-effort), sorted
     *  by size DESCENDING for the "Manage media" screen. A blob no live event names is an ORPHAN
     *  ("Unused", or "Scheduled to send" if a queued post holds it). DM circle ids ("dm:") label
     *  "Direct message". Deleting a row here frees only local bytes — the event stays. Blocking. */
    fun mediaInventory(): List<MediaInventoryRow> {
        if (!ready) return emptyList()
        val circleNames = HashMap<String, String>()
        val scheduledKeys = HashSet<String>()
        (ScheduledStore.items.flatMap { it.media } + PostOutbox.refs).forEach { r -> scheduledKeys.addAll(LocalMedia.normalizedKeys(r)) }
        // key (on-disk storage key) -> owning event (first/newest wins).
        val owner = HashMap<String, Triple<String, String, Long>>()  // key -> (circleId, snippet, ts)
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            circleNames[c.id] = c.name
            val feed = runCatching { social.feed(c.id, nowMs(), null) }.getOrDefault(emptyList())
            for (item in feed) {
                fun attribute(refs: List<String>, body: String, ts: ULong) {
                    val snip = body.take(80)
                    for (r in refs) for (k in LocalMedia.normalizedKeys(r)) if (!owner.containsKey(k)) {
                        owner[k] = Triple(c.id, snip, ts.toLong())
                    }
                }
                attribute(item.media, item.body, item.createdAt)
                item.comments.forEach { cm -> attribute(cm.media, cm.body, cm.createdAt) }
            }
        }
        return LocalMedia.storedBlobs().map { blob ->
            val isVideo = LocalMedia.isVideo(blob.key)
            val isAudio = LocalMedia.isAudio(blob.key)
            val pinned = PinnedMediaStore.isPinned(blob.key)
            val o = owner[blob.key]
            if (o != null) {
                val isDM = o.first.startsWith("dm:")
                MediaInventoryRow(
                    key = blob.key, bytes = blob.bytes, mtimeMs = blob.mtimeMs, isVideo = isVideo, isAudio = isAudio,
                    circleId = o.first,
                    circleName = if (isDM) "Direct message" else (circleNames[o.first] ?: "A circle"),
                    snippet = o.second.ifEmpty { null }, orphan = false, pinned = pinned,
                )
            } else {
                val scheduled = LocalMedia.normalizedKeys(blob.key).any { it in scheduledKeys }
                MediaInventoryRow(
                    key = blob.key, bytes = blob.bytes, mtimeMs = blob.mtimeMs, isVideo = isVideo, isAudio = isAudio,
                    circleId = null,
                    circleName = if (scheduled) "Scheduled to send" else "Unused",
                    snippet = null, orphan = !scheduled, pinned = pinned,
                )
            }
        }.sortedByDescending { it.bytes }
    }

    /** Delete the LOCAL blobs for these rows (the event/metadata stays). A key a live event still
     *  references is recorded in the evicted set with its size, so it renders as a "Download X MB"
     *  placeholder instead of being auto-refetched (that would undo the cleanup). Pinned rows are
     *  skipped. Returns freed bytes. Blocking — call off the main thread. */
    fun deleteSelectedMedia(rows: List<MediaInventoryRow>): Long {
        if (!ready) return 0L
        val inUse = mediaInUseKeys()
        var freed = 0L
        for (row in rows) {
            if (row.pinned) continue
            val referenced = LocalMedia.normalizedKeys(row.key).any { it in inUse }
            freed += LocalMedia.delete(row.key)
            if (referenced) EvictedMediaStore.mark(row.key, row.bytes)
        }
        return freed
    }

    // ---- Local limits (#4) — age/size caps ------------------------------------------------------
    @Volatile private var lastLimitSweepAt = 0L
    @Volatile private var limitSweepInFlight = false

    /** Enforce the device-local age/size caps (Settings ▸ Storage). Deletes local blobs (metadata stays
     *  → placeholder) oldest-first, skipping pinned + in-flight media. [force] bypasses the throttle
     *  (used when the setting changes). No-op when both caps are off. */
    fun enforceLocalLimits(force: Boolean = false) {
        if (!ready || limitSweepInFlight) return
        val maxDays = MediaLimits.maxDays
        val maxGB = MediaLimits.maxGB
        if (maxDays <= 0 && maxGB <= 0) return
        val nowMs = System.currentTimeMillis()
        if (!force && nowMs - lastLimitSweepAt < 600_000L) return   // at most every 10 min otherwise
        lastLimitSweepAt = nowMs
        limitSweepInFlight = true
        scope.launch {
            val r = runCatching {
                val pinnedKeys = PinnedMediaStore.inUseKeys()   // MUST mirror mediaInUseKeys' pin union
                val inUse = mediaInUseKeys()
                LocalMedia.performLimitSweep(maxDays, maxGB, pinnedKeys, inUse)
            }.getOrNull()
            limitSweepInFlight = false
            if (r != null && r.second > 0) {
                for ((key, bytes) in r.third) EvictedMediaStore.mark(key, bytes)
                Log.i("MediaGC", "limit sweep: freed ${r.first}B across ${r.second} files")
            }
        }
    }

    // ---- On-demand download of an evicted blob (#3) ---------------------------------------------

    /** Refs a Download tap is actively fetching, and refs the relay no longer has — drive the
     *  placeholder's spinner / "no longer available" states. Compose-observable. */
    val downloadingMedia = mutableStateListOf<String>()
    val unavailableMedia = mutableStateListOf<String>()

    /** Relays were reachable and NONE holds the blob — we're waiting on the SENDER's device to
     *  upload it. Drives the placeholder's honest "Waiting for sender…" state (Apple parity). */
    val waitingForSenderMedia = mutableStateListOf<String>()
    /** Refs we could not even look for because this device knows no relay for their circle yet —
     *  "Finding a relay…", not "Waiting for sender…" ([NoRelayMediaPolicy]). */
    val findingRelayMedia = mutableStateListOf<String>()

    /** Chunk progress for large chunked relay restores (ref → done/total) — the placeholder's i/n. */
    val mediaRestoreProgress = androidx.compose.runtime.mutableStateMapOf<String, Pair<Int, Int>>()

    /** thumb companion learned from `thumb:` markers while scanning feeds (content ref → thumb ref)
     *  — how a placeholder six composables deep finds its blurred backdrop without the media list. */
    private val thumbOfContent = java.util.Collections.synchronizedMap(HashMap<String, String>())
    fun thumbRefFor(ref: String): String? = thumbOfContent[ref]

    /** The still a video came with (`poster:`), learned the same way. */
    private val posterOfVideo = java.util.Collections.synchronizedMap(HashMap<String, String>())
    /** The small picture that can stand in for [ref] until it can be drawn itself (Apple's `stills`). */
    fun stillRefFor(ref: String): String? = thumbOfContent[ref] ?: posterOfVideo[ref]
    internal fun learnStills(media: List<String>) {
        for (m in media) {
            MediaVariants.parseThumb(m)?.let { (content, thumb) -> thumbOfContent[content] = thumb }
            MediaVariants.parsePoster(m)?.let { (video, poster) -> posterOfVideo[video] = poster }
        }
    }

    /** The bytes for [ref] just landed — clear every transient placeholder state it held. */
    private fun mediaArrived(ref: String) {
        scope.launch(Dispatchers.Main) {
            downloadingMedia.remove(ref)
            waitingForSenderMedia.remove(ref)
            findingRelayMedia.remove(ref)
            unavailableMedia.remove(ref)
            mediaRestoreProgress.remove(ref)
        }
        synchronized(fastReq) { fastReq.remove(ref) }
        synchronized(transferWatch) { transferWatch.remove(ref) }
        restoreMark.remove(ref)
        // "Received" counts EVERY lane (relay restore, peer stream), once per ref — a relay copy and
        // a peer stream can race to land the same blob. It used to count peer reassemblies only.
        val first = synchronized(countedArrivals) {
            if (countedArrivals.size > 20_000) countedArrivals.clear()
            countedArrivals.add(ref)
        }
        if (first) scope.launch(Dispatchers.Main) { SyncMetrics.incIn() }
        unreachableRetries.remove(ref)
        if (wantedMedia.arrived(ref)) SyncMetrics.setPending(wantedMedia.count)
    }

    // ---- Honest transfer progress (see SyncProgress.kt) -----------------------------------------

    /** Refs the missing-media sweep wants and doesn't hold — "media waiting" (persistent across sweeps). */
    private val wantedMedia = MediaWantedSet()
    @Volatile private var lastWantedPruneMs = 0L
    /** Refs already counted into "received" (see [mediaArrived]). */
    private val countedArrivals = HashSet<String>()
    /** Relay reassembly chunks landed per ref — the watchdog's view of relay progress. */
    private val restoreMark = java.util.concurrent.ConcurrentHashMap<String, Int>()
    /** Relay restores in flight: they report nothing until a chunk lands, so a watchdog must not
     *  time out underneath one. */
    private val restoreInFlight = java.util.Collections.synchronizedSet(HashSet<String>())
    /** Visible downloads under a no-progress watchdog: ref → (watch, mark unavailable on stall). */
    private val transferWatch = HashMap<String, Pair<TransferStallWatch, Boolean>>()
    @Volatile private var transferWatchRunning = false
    /** Last time a peer chunk published i/n for a ref — per-chunk Main launches coalesced to ~10 Hz. */
    private val chunkProgressAt = java.util.concurrent.ConcurrentHashMap<String, Long>()

    private fun transferProgressMark(ref: String): Int =
        (synchronized(incomingLock) { incomingMedia[ref]?.got?.size } ?: 0) + (restoreMark[ref] ?: 0)

    /** Keep [ref]'s spinner up until bytes land or none have for [TransferStallWatch.NO_PROGRESS_MS]. */
    private fun watchTransfer(ref: String, markUnavailableOnStall: Boolean) {
        synchronized(transferWatch) {
            val cur = transferWatch[ref]
            if (cur != null) {
                if (markUnavailableOnStall && !cur.second) transferWatch[ref] = cur.first to true
                return
            }
            transferWatch[ref] = TransferStallWatch(transferProgressMark(ref), System.currentTimeMillis()) to markUnavailableOnStall
            if (transferWatchRunning) return
            transferWatchRunning = true
        }
        scope.launch {
            while (true) {
                delay(5_000)
                if (!checkTransferWatches()) break
            }
        }
    }

    /** One watchdog pass. False (and the loop ends) when nothing is left to watch. */
    private fun checkTransferWatches(): Boolean {
        val now = System.currentTimeMillis()
        val stalled = ArrayList<Pair<String, Boolean>>()
        val arrived = ArrayList<String>()
        val more = synchronized(transferWatch) {
            val it = transferWatch.entries.iterator()
            while (it.hasNext()) {
                val (ref, e) = it.next().let { en -> en.key to en.value }
                if (LocalMedia.has(ref)) { it.remove(); arrived.add(ref); continue }
                if (e.first.observe(transferProgressMark(ref), now, busy = restoreInFlight.contains(ref))) {
                    it.remove(); stalled.add(ref to e.second)
                }
            }
            if (transferWatch.isEmpty()) transferWatchRunning = false
            transferWatch.isNotEmpty()
        }
        if (arrived.isNotEmpty() || stalled.isNotEmpty()) scope.launch(Dispatchers.Main) {
            for (ref in arrived) downloadingMedia.remove(ref)
            for ((ref, markUnavailable) in stalled) {
                Log.i("MediaSync", "fetch ${ref.take(10)}: no bytes for ${TransferStallWatch.NO_PROGRESS_MS / 1000}s — download stopped")
                downloadingMedia.remove(ref)
                mediaRestoreProgress.remove(ref)
                // Relays answered and none holds it yet: that is "Waiting for sender…", not gone.
                if (markUnavailable && !waitingForSenderMedia.contains(ref) && !LocalMedia.has(ref)) {
                    if (!unavailableMedia.contains(ref)) unavailableMedia.add(ref)
                    wantedMedia.gaveUp(ref); SyncMetrics.setPending(wantedMedia.count)
                }
            }
        }
        return more
    }

    /** Relays answered and none holds it — an honest different truth from "downloading" (we
     *  aren't) and from "gone forever" (it never arrived anywhere). */
    private fun noteMediaMissingOnRelays(ref: String) {
        if (LocalMedia.has(ref)) return
        scope.launch(Dispatchers.Main) {
            if (!waitingForSenderMedia.contains(ref)) waitingForSenderMedia.add(ref)
        }
    }

    private fun noteMediaFindingRelay(ref: String) {
        if (LocalMedia.has(ref)) return
        scope.launch(Dispatchers.Main) {
            if (!findingRelayMedia.contains(ref)) findingRelayMedia.add(ref)
        }
    }

    /** Honest progress for the placeholder: i/n while a chunked blob reassembles. */
    private fun noteRestoreProgress(ref: String, done: Int, total: Int) {
        scope.launch(Dispatchers.Main) {
            mediaRestoreProgress[ref] = done to total
            if (!downloadingMedia.contains(ref)) downloadingMedia.add(ref)   // a chunked pull IS a download
        }
        // …and something must take that spinner down again if the bytes stop coming.
        watchTransfer(ref, markUnavailableOnStall = false)
    }

    /** Drop [ref]'s i/n. The SPINNER is not this function's to lower: bytes arriving
     *  ([mediaArrived]) or the no-progress watchdog do that — a reassembly that stalls on one relay
     *  may be about to resume on the next, or a direct transfer may be carrying it. */
    private fun clearRestoreProgress(ref: String) {
        restoreMark.remove(ref)
        scope.launch(Dispatchers.Main) {
            mediaRestoreProgress.remove(ref)
        }
    }

    /** User tapped "Download" on a placeholder for a blob we deliberately evicted: clear the eviction
     *  (so the normal missing-media path may fetch it), request it now (relay restore + a direct peer
     *  ask), and surface a spinner. If no bytes arrive for ~45s, mark it unavailable (unless the relays
     *  said the sender hasn't uploaded it yet — that stays "Waiting for sender…"). */
    /** When each ref was last requested because it came on screen — see [requestMediaOnView]. */
    private val viewRequestedAt = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /**
     * A photo (or its placeholder) came on screen without its bytes: fetch it now. Apple parity —
     * iOS requests media when a tile appears. The background sweep deliberately skips FULL-size
     * media for posts older than a week ([BACKFILL_LAZY_MS]), promising it "downloads when it is
     * actually opened"; on Android nothing did that for photos, so a friend's posts older than a week
     * never loaded, whatever the author's phone was doing. Relay first, then a direct ask to peers —
     * the same two lanes the sweep uses — throttled to once a minute per ref, and never for media
     * this device deliberately removed (that tile offers its own Download button).
     */
    fun requestMediaOnView(circleId: String, ref: String) {
        if (LocalMedia.has(ref) || EvictedMediaStore.contains(ref)) return
        val now = System.currentTimeMillis()
        val last = viewRequestedAt[ref]
        if (last != null && now - last < 60_000) return
        viewRequestedAt[ref] = now
        scope.launch { askNearbyAuthor(ref) }   // off main: the ask makes engine calls
        // RELAY FIRST; the direct ask only if the relay misses (it used to go out alongside the
        // restore, so every holder streamed bytes the relay was about to deliver).
        enqueueRestore(circleId, ref, MediaLanes.Lane.VIEW) {
            if (!mayDirectAsk(ref, circleHasRelay = relaysFor(circleId).isNotEmpty())) return@enqueueRestore
            // The direct ask reaches friends' phones, so a fast scroll through an old feed must not
            // become a burst: at most 8 per 20s. The next on-screen appearance (≥1 min later) covers
            // anything the budget skipped.
            val t = System.currentTimeMillis()
            synchronized(viewAskTimes) {
                viewAskTimes.removeAll { t - it > 20_000 }
                if (viewAskTimes.size >= 8) return@enqueueRestore
                viewAskTimes.add(t)
            }
            val payload = nodeIdHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8)
            askForMedia(ref, payload, mediaAskTargets(ref))
        }
    }
    private val viewAskTimes = ArrayList<Long>()

    // ---- Requester patience + author-first asks (Apple FeedStore parity) --------------------

    /** Thumb / poster / preview refs seen by the sweep — ≤32 KB, exempt from the heavy-I/O gate. */
    private val smallMediaRefs = HashSet<String>()
    /** ref → author short id (or [SELF_AUTHOR]) and ref → authored-at ms, learned from the sweep. */
    private val mediaRefAuthor = HashMap<String, String>()
    private val mediaRefBornAt = HashMap<String, Long>()
    /** Direct asks sent per ref this session (drives the author-first → everyone widening). */
    private val directAskCount = HashMap<String, Int>()
    private val SELF_AUTHOR = MediaAsk.SELF_AUTHOR

    private fun noteMediaOrigin(ref: String, authorShort: String, isMe: Boolean, createdAt: ULong) {
        synchronized(mediaRefAuthor) {
            if (mediaRefAuthor.size > 5000) { mediaRefAuthor.clear(); mediaRefBornAt.clear() }
            mediaRefAuthor[ref] = if (isMe) SELF_AUTHOR else authorShort
            mediaRefBornAt[ref] = createdAt.toLong()
        }
    }

    private val hintReasks = HashMap<String, Pair<Int, Long>>()      // ref -> (re-asks so far, last at ms)
    private val introNudgedAt = HashMap<String, Long>()               // "author|circle" -> last nudge ms

    /**
     * A friend hinted "it's on a relay" but this device knows no relay for the circle, so the hint
     * cannot be acted on. Re-ask at once (the author streams after [HeavyWorkPolicy.MAX_RELAY_HINTS]
     * hints rather than one per sweep) and nudge them to re-announce the circle relay (a Hello makes
     * them re-send it). See [NoRelayMediaPolicy].
     */
    private fun onUnusableRelayHint(circleId: String, ref: String, author: String) {
        if (relaysFor(circleId).isNotEmpty() || LocalMedia.has(ref)) return
        val now = System.currentTimeMillis()
        val reask = synchronized(hintReasks) {
            val (n, last) = hintReasks[ref] ?: (0 to 0L)
            if (!NoRelayMediaPolicy.reAskAfterUnusableHint(false, n, if (n == 0) null else last, now)) false
            else {
                hintReasks[ref] = (n + 1) to now
                if (hintReasks.size > 5000) hintReasks.clear()
                true
            }
        }
        if (reask) {
            Log.i("MediaSync", "hint for ${ref.take(10)} but no relay known for $circleId — re-asking ${author.take(8)} so they stream it")
            askForMedia(ref, nodeIdHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8), listOf(author))
        }
        val nudge = synchronized(introNudgedAt) {
            val k = "$author|$circleId"
            if (!NoRelayMediaPolicy.introNudgeDue(false, introNudgedAt[k], now)) false
            else { introNudgedAt[k] = now; if (introNudgedAt.size > 500) introNudgedAt.clear(); true }
        }
        if (nudge) {
            Log.i("MediaSync", "no relay known for $circleId — asking ${author.take(8)} to re-announce theirs")
            sendHello(circleId, author, resendHistory = false)
        }
    }

    /** The author is right here: ask them now, BESIDE the relay. The relay restore runs in the serial
     *  media lane, where a stalled upload (or no internet) keeps its miss from ever arriving. */
    private fun askNearbyAuthor(ref: String) {
        if (LocalMedia.has(ref) || HeavyWorkMonitor.current.suspendHeavyIO) return
        val author = nearbyAuthor(ref) ?: return
        askForMedia(ref, nodeIdHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8), listOf(author))
    }

    /** May a relay miss for [ref] fall through to asking peers directly right now? */
    private fun mayDirectAsk(ref: String, circleHasRelay: Boolean): Boolean {
        val now = System.currentTimeMillis()
        val born = synchronized(mediaRefAuthor) { mediaRefBornAt[ref] }
        val small = synchronized(smallMediaRefs) { smallMediaRefs.contains(ref) }
        val cond = HeavyWorkMonitor.current
        val ok = HeavyWorkPolicy.mayDirectAskAfterRelayMiss(
            small = small, circleHasRelay = circleHasRelay,
            ageMs = born?.let { if (now >= it) now - it else 0L }, userInitiated = false, c = cond,
            holderNearby = nearbyAuthor(ref) != null)
        // A fresh item the relay does not have yet may be on a phone in this room: look for it.
        if (!ok) lookForNearby()
        if (!ok) Log.i("MediaSync", "fetch ${ref.take(10)}: relay miss — waiting for the relay, not asking peers (${if (cond.suspendHeavyIO) cond.reason else "fresh"})")
        return ok
    }

    /**
     * Who, among my FRIENDS, a direct media ask goes to. It used to be every contact, every time —
     * so every holder answered at once and each streamed the whole file. Ask the AUTHOR first (they
     * hold it by definition); my own media → no friend (my own devices get the ask separately). After
     * [HeavyWorkPolicy.TARGETED_ASKS_BEFORE_BROADCAST] targeted asks, widen to every contact so media
     * whose author is offline can still come from another holder.
     */
    private fun mediaAskTargets(ref: String): List<String> {
        val all = contacts.map { it.idHex }
        val (n, author) = synchronized(mediaRefAuthor) {
            val n = (directAskCount[ref] ?: 0) + 1
            directAskCount[ref] = n
            if (directAskCount.size > 2000) directAskCount.clear()
            n to mediaRefAuthor[ref]
        }
        return MediaAsk.targets(all, n, author, HeavyWorkPolicy.TARGETED_ASKS_BEFORE_BROADCAST)
    }

    fun downloadEvicted(ref: String) {
        if (!MediaRefSafety.isSafe(ref)) return
        EvictedMediaStore.clear(ref)
        unavailableMedia.remove(ref)
        // A tap retry restarts every lane from the top: the fresh-lane schedule, the session
        // unopenable mark (the author may have re-sealed the stored copy since), and the waiting
        // state (Apple parity).
        waitingForSenderMedia.remove(ref)
        unopenableMedia.remove(ref)
        synchronized(fastReq) { fastReq.remove(ref) }
        if (LocalMedia.has(ref)) return
        if (!downloadingMedia.contains(ref)) downloadingMedia.add(ref)
        // The rest decodes every circle's feed to find the ref — a Download tap is on main.
        if (onMainThread()) { scope.launch { startEvictedDownload(ref) }; return }
        startEvictedDownload(ref)
    }

    private fun startEvictedDownload(ref: String) {
        // Find the circle that references this ref (for the relay restore key + a scoped direct ask).
        val circleId = runCatching {
            social.circles().firstOrNull { c ->
                social.feed(c.id, nowMs(), null).any { item ->
                    item.media.contains(ref) || item.comments.any { it.media.contains(ref) }
                }
            }?.id
        }.getOrNull()
        // Direct peer ask (tiny frame, no blob in RAM) — same per-ref request requestMissingMedia makes.
        // A person tapped Download, so no freshness patience — but still relay FIRST when there is a
        // circle to restore from, and never while heavy I/O is suspended (a call, Battery Saver, hot).
        val payload = nodeIdHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8)
        val ask = {
            if (HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small = false, circleHasRelay = true, ageMs = null,
                    userInitiated = true, c = HeavyWorkMonitor.refresh())) {
                askForMedia(ref, payload, mediaAskTargets(ref))   // resumes from a partial when we hold one
            }
        }
        if (circleId != null) enqueueRestore(circleId, ref, MediaLanes.Lane.VIEW) { ask() }   // relay-first (mailbox → HTTP → S3 → iroh)
        else ask()
        // Down when the bytes land, or after ~45s with NO new bytes by any lane — not on a fixed
        // timer that fired mid-transfer and called a still-arriving photo "No longer available".
        watchTransfer(ref, markUnavailableOnStall = true)
    }

    // ---- Missing-media fetch lanes (fresh vs old; Apple FeedStore parity) -----------------------
    //
    // FRESH lane: refs referenced by events created < 5 min ago retry on a fast bounded backoff
    // (5s → 10s → 20s → 45s → 90s, then park) with their OWN 5s re-sweep — so a post's media drops
    // in seconds after the author's upload lands, instead of waiting out the flat 5-min throttle.
    // The fresh state is in-memory: freshness itself expires in minutes.
    private val FRESH_EVENT_MS = 5 * 60_000L
    /** Feed recompose floor while a bulk import writes — see [importFeedBump]. */
    private val IMPORT_BUMP_MS = 500L
    /** State-write floor while a bulk import runs — see [persistCoalesced]. */
    private val PERSIST_COALESCE_MS = 3_000L
    /** Older than this and a newly-ingested post is BACKFILL (archive import / history sync), not
     *  news — its full-size media prefetch becomes lazy. See the `backfill` gate in
     *  [requestMissingMedia]. A week is well past anything the live feed treats as recent, so
     *  normal posting and catch-up after a few days offline are unaffected. Apple parity. */
    private val BACKFILL_LAZY_MS = 7 * 24 * 60 * 60 * 1000L
    private val FAST_STEPS = longArrayOf(5_000, 10_000, 20_000, 45_000, 90_000)
    private val fastReq = HashMap<String, Pair<Int, Long>>()   // ref -> (attempts, dueMs)
    @Volatile private var fastSweepArmed = false

    /** Keep a 5s re-sweep alive exactly while fresh refs are still retrying. */
    private fun armFastMediaSweep() {
        if (fastSweepArmed) return
        fastSweepArmed = true
        scope.launch {
            delay(5_000)
            fastSweepArmed = false
            requestMissingMedia()
        }
    }

    /** Fetch missing feed media: try the circle relay (haven/media/<ref>) first, then ask contacts. */
    fun requestMissingMedia() {
        if (!ready) return
        // It walks every circle's feed through the engine — off main, like the probe below.
        if (onMainThread()) { scope.launch { requestMissingMedia() }; return }
        // OFF-THREAD, always. requestMissingMedia is called from the main thread (foreground
        // resume, feed refresh), and an open-probe is real crypto over real bytes — on a mid-range
        // phone with a 167 MB blob that is a visible UI freeze. It also decrypts file→file for a
        // large blob, which is disk-bound on top. Nothing here needs to be synchronous.
        if (verifySweepDue()) scope.launch(Dispatchers.IO) { runCatching { verifyHeldMedia() } }
        val myHex = nodeIdHex
        val nowMs = System.currentTimeMillis()
        val now = nowMs()
        val missing = LinkedHashMap<String, Pair<String, Boolean>>()   // ref -> (circleId, fresh)
        val thumbs = LinkedHashMap<String, String>()   // thumb ref -> circleId (prefetched unconditionally)
        val priorityThumbs = LinkedHashSet<String>()   // recent posts' small companions → the priority lane
        for (c in social.circles()) {
            // The core's feed is OLDEST-FIRST. Walk it NEWEST-first: `missing` is insertion-ordered
            // and drained serially, so oldest-first put the newest post's media LAST — behind a
            // week of refs a fresh device can never open. See [MediaRestorePlan].
            val feed = runCatching { social.feed(c.id, now, null) }.getOrDefault(emptyList()).asReversed()
            var rank = -1
            for (item in feed) {
                rank++
                // FRESH = the referencing event is < 5 min old — its media rides the fast lane.
                val fresh = now >= item.createdAt && (now - item.createdAt) < FRESH_EVENT_MS.toULong()
                // Skip synthetic refs (geo: location pins): they carry no fetchable bytes, so counting
                // them keeps the pending metric pinned above 0 forever and fires a doomed fetch each sweep.
                // Skip refs the user DELIBERATELY evicted ("Manage media" / local-limit sweep): auto-
                // refetching would silently undo the freed space. They re-download only on an explicit
                // "Download" tap (downloadEvicted clears the eviction first), and are excluded from the
                // pending metric too (never added to `missing`). Media never evicted still fetches.
                // Skip refs whose relay copy was found and could not be opened (acceptFetchedBlob):
                // re-fetching them just re-downloads the same unopenable bytes; only the author's
                // re-seal fixes them, and the set is dropped on restart so a repair is picked up.
                // [unopenableMedia] is deliberately NOT a gate here — it gates the RELAY half of the
                // fetch instead (see [enqueueRestore] below). The flag means "the stored copy we
                // downloaded could not be decrypted", which is a statement about a relay blob and
                // nothing else. Excluding the ref from the scan also silenced the PEER ask, which
                // travels a different lane under a different key (the account-derived own-media key)
                // and is frequently the one that works — so a relay copy sealed to a recipient set
                // we're not in would kill an own-device transfer that was actively succeeding,
                // mid-flight, with nothing left to re-ask. (Apple hit exactly that: a peer transfer
                // died at 823/1231 chunks the instant a relay copy failed to open.)
                fun consider(ref: String, authorShort: String = item.authorShort, isMe: Boolean = item.isMe,
                             createdAt: ULong = item.createdAt) {
                    if (LocalMedia.isSynthetic(ref) || LocalMedia.has(ref) ||
                        EvictedMediaStore.contains(ref)) return
                    val prior = missing[ref]
                    if (prior == null || (fresh && !prior.second)) missing[ref] = c.id to fresh
                    // Who to ask (author first) and how fresh it is (relay patience) — see askForMedia.
                    noteMediaOrigin(ref, authorShort, isMe, createdAt)
                }
                // BACKFILL IS LAZY (Apple parity). A post whose creation date is far older than now
                // did not just happen — it arrived from an archive import or a history sync.
                // Prefetching those eagerly is how ONE member importing a back-catalogue turns into
                // every other member silently downloading gigabytes: an Instagram archive is ~370
                // posts / 1100 files / 1.2 GB, and a viewer on the DEFAULT retention (0 = forever)
                // expires none of it. Thumbs and posters below still prefetch (≤32 KB by contract),
                // so backfilled history renders as browsable tiles and the full photo/video
                // downloads when it is actually opened. Fresh posts are untouched.
                val backfill = now >= item.createdAt &&
                    (now - item.createdAt) > BACKFILL_LAZY_MS.toULong()
                if (!backfill) item.media.forEach { consider(it) }
                // Thumb companions: remember the pairing (feeds the blurred placeholder).
                learnStills(item.media)
                // Small companions — previews, thumbs, posters — prefetch for EVERY post regardless of
                // lane/data saver (≤32 KB by contract). Each is named only inside its marker, so the
                // content walk above never asks for one. PREVIEWS lead: on a satellite link the preview
                // is the only blob its sender uploads, and it used to be fetched only from the
                // background-notification path, so a foreground receiver never asked for it (e2e
                // `satellite preview blob (stub→) → android`). POSTERS ride here too rather than in
                // `missing`, where a video tile waited behind full-size clips and generated its own
                // poster instead. iOS parity.
                val thumbPriority = MediaRestorePlan.thumbLane(rank, backfill) == MediaRestorePlan.Lane.PRIORITY
                for (small in MediaVariants.prefetchCompanions(item.media)) {
                    if (!LocalMedia.has(small) && !unopenableMedia.contains(small)) {
                        thumbs[small] = c.id
                        if (thumbPriority) priorityThumbs.add(small)
                    }
                }
                // Same lazy rule as the post — a backfilled thread's attachments load on tap.
                if (!backfill) item.comments.forEach { cm ->
                    cm.media.forEach { consider(it, cm.authorShort, cm.isMe, cm.createdAt) }
                }
                // GIF reactions (`gif:<ref>`) are sealed media that no post's media list names.
                for (r in item.reactions) EmojiTokens.gifRefOf(r.emoji)?.let { consider(it) }
                for (cm in item.comments) for (r in cm.reactions)
                    EmojiTokens.gifRefOf(r.emoji)?.let { consider(it, cm.authorShort, cm.isMe, cm.createdAt) }
            }
            // The circle's custom emoji images ride the same sweep (a member added them; nothing else
            // names those refs). Small by contract, so they always count as fresh.
            for (e in CircleEmojiStore.entries(c.id)) {
                val ref = e.contentRef
                if (LocalMedia.isSynthetic(ref) || LocalMedia.has(ref) || EvictedMediaStore.contains(ref)) continue
                missing[ref] = c.id to true
            }
        }
        // "Media waiting" = the persistent wanted-set (iOS parity), minus what has been given up on
        // ("No longer available") until a retry clears that.
        val unavailableNow = unavailableMedia.toSet()
        wantedMedia.discover(missing.keys.filter { it !in unavailableNow })
        if (nowMs - lastWantedPruneMs > 30_000) {
            lastWantedPruneMs = nowMs
            wantedMedia.prune { it !in missing && (LocalMedia.has(it) || EvictedMediaStore.contains(it) || it in unavailableNow) }
        }
        SyncMetrics.setPending(wantedMedia.count)
        synchronized(smallMediaRefs) {
            if (smallMediaRefs.size > 5000) smallMediaRefs.clear()
            smallMediaRefs.addAll(thumbs.keys)
        }
        // Full-size prefetch waits out a call / Battery Saver / heat; thumbs (below) never do. The
        // gate lifting re-runs this pass (heavyWorkLifted), so nothing needs to stay armed.
        val prefetchSuspended = HeavyWorkMonitor.refresh().suspendHeavyIO
        // Per-circle breakdown. A whole-set count hid the thing that mattered: every ref in flight
        // belonged to `default` and not one came from a dm: circle, so DM media was never being
        // ASKED for — which looks identical to "DM media won't decrypt" from the outside.
        run {
            val byCircle = missing.values.groupingBy { it.first }.eachCount()
            val items = runCatching { social.circles() }.getOrDefault(emptyList()).associate { c ->
                c.id.take(24) to runCatching { social.feed(c.id, now, null) }.getOrDefault(emptyList())
                    .sumOf { it.media.size + it.comments.sumOf { cm -> cm.media.size } }
            }
            android.util.Log.i("MediaSync", "missing by circle=${byCircle.mapKeys { it.key.take(24) }} | mediaRefsInFeed=$items")
        }
        android.util.Log.i("MediaSync", "requestMissing missing=${missing.size} firstFew=${missing.keys.take(3)} defaultRelay=${defaultRelayHex.take(12)} relayNodes=${relayNodes.mapValues { it.value.map { n -> n.take(10) } }}")
        // THROTTLE: a missing ref used to be direct-requested from EVERY contact on every sweep, so a
        // backlog of missing media flooded the network with hundreds of thousands of frames per cycle
        // (drowning real delivery — the iOS flood bug). Direct-request each ref at most once per 5 min and
        // only a handful per cycle; the content-addressed relay/mailbox restore below is the real path and
        // is idempotent, so it carries the bulk without flooding. FRESH refs bypass the 5-min throttle on
        // their own bounded schedule (FAST_STEPS) — that is what makes media drop in WITH the post.
        var directBudget = 8
        var fastActive = false
        // ROUND-ROBIN ACROSS CIRCLES. `missing` is insertion-ordered, and the restore queue below is
        // SERIALIZED — one blob at a time — so whichever circle is enumerated first owns the queue.
        // In practice that was `default` with 45 refs, every one of them old media this device can
        // never open (it was not a recipient when they were sealed). They fail, get dropped, and are
        // re-added by the very next scan, so a DM's 2 refs sat behind a permanently doomed backlog
        // and were never requested at all. That is indistinguishable, from the outside, from "DM
        // media won't decrypt" — but nothing was ever fetched to decrypt.
        //
        // Interleaving by circle bounds the damage a stuck circle can do to the others: a backlog
        // still drains slowly, but it can no longer starve a conversation that is working fine.
        val ordered = MediaRestorePlan.interleave(missing.entries.groupBy { it.value.first }.values.map { it.toList() })
        for ((ref, info) in ordered.map { it.key to it.value }) {
            if (prefetchSuspended) break
            val (circleId, fresh) = info
            if (fresh) {
                val st = synchronized(fastReq) { fastReq[ref] } ?: (0 to 0L)
                if (st.first >= FAST_STEPS.size) continue   // fast rounds spent — parked (ages into old lane)
                fastActive = true
                if (nowMs < st.second) continue             // not due yet
                synchronized(fastReq) {
                    fastReq[ref] = (st.first + 1) to (nowMs + FAST_STEPS[st.first])
                    if (fastReq.size > 500) fastReq.keys.retainAll(missing.keys)
                }
                // The relay half only for refs whose stored copy opened (or was never tried): re-pulling
                // a blob we already know we cannot decrypt repairs nothing and costs a full download
                // each sweep. The peer ask goes out regardless for those — see `consider` — but for
                // everything else only AFTER the relay misses, and for a fresh ref not at all until
                // its relay patience runs out (the author's upload is most likely still running).
                requestedRefs.add(ref)
                val payload = myHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8)
                askNearbyAuthor(ref)
                if (unopenableMedia.contains(ref)) {
                    if (mayDirectAsk(ref, circleHasRelay = false)) askForMedia(ref, payload, mediaAskTargets(ref))
                } else {
                    enqueueRestore(circleId, ref, priority = MediaRestorePlan.fullSizeLane(fresh) == MediaRestorePlan.Lane.PRIORITY) {
                        if (mayDirectAsk(ref, circleHasRelay = true)) askForMedia(ref, payload, mediaAskTargets(ref))
                    }
                }
                continue
            }
            // The relay fetch goes through the download lanes (a few at a time) instead of one concurrent
            // coroutine per missing ref — which used to pull the whole library into memory and OOM-crash.
            val relayTried = !unopenableMedia.contains(ref)
            // AN ACTIVE PEER TRANSFER GETS A FASTER HEARTBEAT THAN THE 5-MINUTE COOLDOWN.
            //
            // That cooldown is sized for a ref nobody is sending: don't nag. A partial that is still
            // GROWING is the opposite case — the bytes are arriving, but a serve is ONE pass over the
            // file and then it ends, so the remainder only moves if we ask again. At five minutes a
            // large video crawls, and a pass that ends near the tail looks stopped entirely. (Apple:
            // a transfer sat at 1101/1231 with the sender online and holding the rest, because nothing
            // re-asked.) [askForMedia] upgrades to frame 33, so each heartbeat costs the sender only
            // the windows we still lack.
            val inFlight = synchronized(incomingLock) {
                incomingMedia[ref]?.let { it.got.isNotEmpty() && it.got.size < it.total } ?: false
            }
            val cooldown = if (inFlight) 10_000L else 300_000L
            val stale = (mediaReqAt[ref]?.let { nowMs - it > cooldown } ?: true)
            val allowDirect = stale && directBudget > 0
            if (!allowDirect) {
                if (relayTried) enqueueRestore(circleId, ref)
                continue
            }
            // Peer re-request (tiny frame, no blob in RAM) stays throttled/budgeted so we never flood,
            // and now goes out only when the relay restore MISSES (a growing partial's heartbeat goes
            // straight out — the bytes are already arriving from a peer). resumes from a partial.
            mediaReqAt[ref] = nowMs; directBudget--
            requestedRefs.add(ref)
            val payload = myHex.toByteArray(Charsets.UTF_8) + ref.toByteArray(Charsets.UTF_8)
            val ask = { if (mayDirectAsk(ref, circleHasRelay = relayTried)) askForMedia(ref, payload, mediaAskTargets(ref)) }
            askNearbyAuthor(ref)
            if (relayTried && !inFlight) enqueueRestore(circleId, ref) { ask() } else {
                if (relayTried) enqueueRestore(circleId, ref)
                ask()
            }
        }
        if (fastActive) armFastMediaSweep()
        // Thumbs: no lanes, no data-saver gate — they are what makes the loading placeholder look
        // like the photo. The restore queue's own dedup bounds the re-asks.
        // The recent posts' companions ride the PRIORITY lane (newest first — `thumbs` is insertion-
        // ordered newest-first), the rest of the history queues behind the full-size backlog.
        for ((t, cid) in thumbs) if (t in priorityThumbs) enqueueRestore(cid, t, priority = true)
        for ((t, cid) in thumbs) if (t !in priorityThumbs) enqueueRestore(cid, t)
        if (mediaReqAt.size > 4000) mediaReqAt.clear()   // bound the throttle map
    }

    /**
     * Relay order for MEDIA transfers: relays with a plain-HTTP interface FIRST (the DEFAULT
     * cross-NAT media transport), then S3 buckets (only present when the user configured one —
     * rare), then iroh-only relays. HTTP/S3 are plain HTTP(S) so they traverse ANY NAT; the iroh
     * blob ALPN (haven/blob/1) is kept as an opportunistic fast-path only: the noq/iroh fork drops
     * its outbound SendDatagram over a pure-relay (cross-NAT) path, so a blob dial that has to
     * cross a NAT stalls 30s and dies while messaging on the same relay path works. Stable sort.
     */
    // Relay node ids to MIRROR media to / FETCH media from — the circle's own relays PLUS every other
    // known ACTIVE relay. Media keys (haven/media/<ref>) are content-addressed AND permission-free on a
    // relay (unlike mailbox keys, which are circle-membership gated — a relay can ERR-forbid a device for
    // messages while still storing its media), so a blob may safely live on ANY relay the members can
    // reach. Broadening beyond the circle's own (possibly all-NAT'd) relays is what lands media when a
    // circle's relays are all offline/unreachable but some OTHER known relay is reachable — that relay
    // accepts the media even though it forbids the device's mailbox writes. Content-addressed keys make
    // the extra puts idempotent, unreachable relays fail fast + back off, and mesh anti-entropy replicates
    // the blob onto the circle's own relays once they return. allRelays() is already active-only. Mailbox/
    // message paths stay on relaysFor(circleId) — those keys ARE permission-gated. iOS SharedStore.mediaDests
    // parity (s3: pseudo-nodes are kept here because Android's upload/fetch handle them in-list).
    private fun mediaRelaysFor(circleId: String): List<String> {
        val nodes = LinkedHashSet<String>()
        nodes.addAll(relaysFor(circleId))
        nodes.addAll(allRelays())
        return nodes.sortedByDescending { hex ->
            when {
                // Rank on URLs we could actually USE (httpUrlsFor drops a LAN address we aren't on),
                // or an unreachable 192.168.x announce still sorts a relay to the front of the media
                // order and every operation pays its connect timeout before falling through to iroh.
                relayEntries[hex]?.let { httpUrlsFor(it).isNotEmpty() } == true -> 2
                hex.startsWith("s3:") -> 1
                else -> 0
            }
        }
    }

    // ---- Relay plain-HTTP media interface (client side) ------------------------------------------
    // GET/PUT against a relay's HTTP interface (see core httprelay.rs): `<base>/k/<key>`. Result
    // semantics: failure = URL unreachable (back it off + try the next URL), success(null) = relay
    // reached but doesn't hold the key (a real MISS — the iroh path serves the same store, so don't
    // bother dialing it for the same key).
    //
    // AUTHORIZATION: each request is SIGNED by this device's transport key rather than gated on a
    // shared bearer token. The relay verifies the signature to learn WHO is asking, then runs the
    // same circle-membership check as the iroh path. The frame-19 token is mixed into the signed
    // transcript instead of being sent, so it never crosses the wire.
    //
    // The seed MUST be the one HavenNode.start binds the transport to (DeviceKeyStore's per-device
    // seed), or the relay sees a node id in no roster and answers 403.

    private val httpUrlBad = SharedCollections.map<Long>()   // url -> retry-after epoch ms ([RelayDoor])
    private val relayDoors = java.util.concurrent.ConcurrentHashMap<String, RelayDoor.Record>()
    private val baseAliveProbes = AliveProbeCache()

    /**
     * The relay's usable HTTP URLs from where WE are — empty means "iroh-only", which is the honest
     * answer rather than a fast path that cannot work.
     *
     * PRIVATE addresses are dropped unless we are on that subnet ourselves. A relay hosted in the app
     * announces every LAN IPv4 it has, which is right for a member on the same network and useless to
     * everyone else — a `192.168.4.x` URL cannot be reached from a `10.0.0.x` network, ever. Those
     * URLs are tried FIRST anyway (HTTP is the preferred media path, see mediaRelaysFor), so every
     * remote member burned a connect attempt and a timeout per operation on an address that could
     * never work, then fell through to iroh in a worse state. In one 20-minute field window every
     * single media failure was this.
     *
     * It is also why the Dockerised NAS relay behaved better than the in-app relays: it announces no
     * HTTP interface at all, so callers go straight to the path that works. iOS
     * `RelayMailboxStore.httpInterface` parity.
     */
    /** Active HTTP-capable relays as (node hex, usable base URLs, token) — relay emoji packs read these. */
    internal fun relayHttpTargets(): List<Triple<String, List<String>, String>> =
        relayEntries.values.filter { it.active && !it.isS3 }
            .map { Triple(it.hex, httpUrlsFor(it), it.httpToken) }
            .filter { it.second.isNotEmpty() }

    private fun httpUrlsFor(e: RelayEntry): List<String> =
        // haven_no_net: the whole relay HTTP lane hangs off this lookup — hello put/fetch, mailbox
        // LIST/GET, announce, self-sync slots, media. Refusing here retires all of it through the
        // branch every caller already handles, and (unlike failing the requests) marks no URL bad
        // and records no health, so a harness run leaves the persisted relay state untouched.
        if (HavenOffline.enabled || e.httpToken.isEmpty()) emptyList()
        else e.httpUrls.filter { urlPlausiblyReachable(it) && (httpUrlBad[it] ?: 0L) < System.currentTimeMillis() }

    /** Is this URL worth trying from where we are? Public hosts always; a private address only when
     *  one of our own interfaces sits on the same /24. The rule itself lives in [RelayUrls] (pure +
     *  unit-tested); this only supplies where "here" currently is. */
    private fun urlPlausiblyReachable(url: String): Boolean =
        RelayUrls.plausiblyReachable(url, RelayUrls.prefixes(lanIPv4s()))
    /** This address just answered: it is there, whatever another request meets. */
    private fun noteHttpAnswered(url: String) {
        val door = relayDoors.getOrPut(url) { RelayDoor.Record() }
        synchronized(door) { door.answered(System.currentTimeMillis()) }
    }

    /** One request to a relay, made once more where [RelayDoor.retryAfterMs] says that helps. */
    private inline fun <T> askRelay(base: String, once: () -> Result<T>): Result<T> {
        val first = once()
        val wait = RelayDoor.retryAfterMs(first.exceptionOrNull())
        if (wait == null) { if (first.isSuccess) noteHttpAnswered(base); return first }
        if (wait > 0) Thread.sleep(wait)
        return once().also {
            if (it.isSuccess) noteHttpAnswered(base)
            // Freshly signed and still unverifiable: we may hold an old token.
            else if ((it.exceptionOrNull() as? RelayForbidden)?.code == 401) noteUnverified(base)
        }
    }

    /** A home address answers fast or not at all; one across the internet on a weak signal can need longer
     *  than four seconds just to connect. */
    private fun connectTimeoutFor(base: String): Int =
        if (RelayUrls.isIpLiteral(runCatching { java.net.URI(base).host }.getOrNull()?.trim('[', ']').orEmpty())) 4_000 else 10_000

    private fun markHttpUrlBad(url: String) {
        val now = System.currentTimeMillis()
        val door = relayDoors.getOrPut(url) { RelayDoor.Record() }
        val until = synchronized(door) {
            if ((httpUrlBad[url] ?: 0L) > now) return   // several requests that fail together are one failure
            door.failed(now)
        } ?: return
        httpUrlBad[url] = until
        // The fabric filters on this same signal, so re-apply it now rather than waiting for the
        // next unrelated relay edit — this is the moment rendezvous should stop using a dead host.
        refreshHavenFabric()
    }

    /**
     * Connect-time rule for a relay reached by a DNS NAME: the name is resolved here first and the
     * request goes ahead only when EVERY answer is one a relay may use (see [RelayUrls.refusedAnswer]): a public-looking name cannot be pointed at loopback,
     * the local network or a metadata address (the owner's own relays may use a private one). This
     * up-front check keeps the failure cheap and the error plain; the connection itself is then made by
     * [openRelayConn] to exactly the addresses [RelayPinnedDns] checked, with no second lookup, so a
     * record that changes in between cannot redirect it. IP literals are not resolved and are judged by
     * the URL rules. */
    private fun relayDnsGuard(base: String) {
        val host = runCatching { java.net.URI(base).host }.getOrNull()?.lowercase()?.trim('[', ']') ?: return
        if (RelayUrls.isIpLiteral(host)) return
        val trusted = relayHostOwnerTrusted(host)
        var answers: List<String> = emptyList()
        val refused = RelayUrls.refusedAnswer(host, trusted) { h -> relayNameResolver(h).also { answers = it } }
        if (!trusted && RelayUrls.refusedForPrivateAnswer(host, answers)) notePrivateRefusal(host)
        if (refused != null) throw java.io.IOException("relay name resolves to an address a relay may not use")
    }

    /** Hosts whose DNS answer was refused only because it was a private or tailnet address, since the app
     *  started. Memory only: it tells "a relay name this phone could not use at home" apart from every
     *  other failure, so an entry an upgrade could not place can ask the owner once. */
    private val privateRefusedHosts: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    internal fun notePrivateRefusal(host: String) {
        if (privateRefusedHosts.size < 256 && privateRefusedHosts.add(host.lowercase())) bumpRelays()
    }

    /** The relays an upgrade could not place whose name has since been refused for a private answer: the
     *  owner's one question ("we could not tell how this relay was added"). */
    fun relayOwnerDecisions(): List<RelayEntry> =
        relayEntries.values.filter { RelayUrls.awaitsOwnerDecision(it, privateRefusedHosts) }.sortedBy { it.hex }

    /** The owner's answer: keep it (their relay; a private or tailnet answer is then fine) or leave it as
     *  an announced relay. Either way it is not asked about again. */
    fun resolveRelayOwnerDecision(hex: String, keep: Boolean) {
        val e = relayEntries[hex] ?: return
        relayEntries[hex] = e.copy(ownerAdded = e.ownerAdded || keep, ownerTrustUnsure = false)
        saveRelayNodes()
        refreshHavenFabric()
        bumpRelays()
    }

    /** Is [host] the name of a relay the owner added (its private or tailnet answer is then fine)? */
    private fun relayHostOwnerTrusted(host: String): Boolean = relayEntries.values.any { e ->
        e.ownerAdded && (e.httpUrls + e.derpUrl).any { u -> runCatching { java.net.URI(u).host }.getOrNull()?.lowercase() == host }
    }

    /** One relay request's connection. The name is resolved and checked once, by [RelayPinnedDns], and
     *  the connection is made to exactly the addresses that were checked. */
    private fun openRelayConn(url: String): RelayConn = RelayConn(url, relayDns)

    /** The one resolver every relay request uses. It reads [relayEntries] and [relayNameResolver] live
     *  on each lookup, and being a single instance lets the shared client reuse pooled connections. */
    private val relayDns: okhttp3.Dns by lazy {
        RelayPinnedDns(ownerTrusted = ::relayHostOwnerTrusted, onPrivateRefusal = ::notePrivateRefusal, resolve = { h ->
            relayNameResolver(h).map { java.net.InetAddress.getByName(it) }
        })
    }

    /** The resolver [relayDnsGuard] uses; a unit test swaps it (the JVM has no network to ask). */
    internal var relayNameResolver: (String) -> List<String> = { h ->
        java.net.InetAddress.getAllByName(h).map { it.hostAddress.orEmpty().substringBefore('%') }
    }

    private fun httpKeyUrl(base: String, key: String) = "${base.trimEnd('/')}/k/${android.net.Uri.encode(key, "/")}"

    /**
     * Sign ONE request. Never cache the result: it carries a timestamp, a one-shot nonce and a
     * digest of THIS body, so a reused header is a replay and the relay refuses it. `key` is the raw
     * (un-encoded) store key — the relay percent-decodes the path before it verifies.
     */
    private fun httpAuth(token: String, method: String, key: String, body: ByteArray): String? =
        httpAuthSigner(token, method, key, body)

    /** Signs one relay request. A var only so a JVM test can stand in for the device key, which lives
     *  behind the native core; production never reassigns it. */
    internal var httpAuthSigner: (token: String, method: String, key: String, body: ByteArray) -> String? =
        { token, method, key, body ->
            runCatching {
                httpAuthHeader(DeviceKeyStore.deviceAccount().secretSeed(), token, method, key, body)
            }.getOrNull()
        }

    /**
     * The relay REFUSED us — it is reachable and healthy, we are simply not (yet) a member it
     * recognizes. Distinct from a transport failure because the remedies are opposite: a broken
     * endpoint should be backed off, whereas a refusal should trigger a device-roster publish and a
     * retry. Folding the two together is what made a permissions problem present as MISSING media:
     * the 403 became a plain failure → markHttpUrlBad → the relay was skipped for two minutes → the
     * blob was reported as absent, while it sat on that relay's disk the whole time. iOS
     * SharedStore.RelayForbidden parity.
     */
    class RelayForbidden(val code: Int = 403) : java.io.IOException("relay refused (401/403)")

    internal fun relayHttpGet(base: String, token: String, key: String): Result<ByteArray?> =
        askRelay(base) { relayHttpGetOnce(base, token, key) }
            .also { if (it.getOrNull() != null) baseAliveProbes.noteAlive(base) }   // its next miss is a real one
    private fun relayHttpGetOnce(base: String, token: String, key: String): Result<ByteArray?> = runCatching {
        if (HavenOffline.enabled) throw java.io.IOException("offline (haven_no_net)")
        relayDnsGuard(base)
        val auth = httpAuth(token, "GET", key, ByteArray(0)) ?: throw java.io.IOException("cannot sign relay GET")
        val c = openRelayConn(httpKeyUrl(base, key)).apply {
            connectTimeout = connectTimeoutFor(base); readTimeout = 30000
            setRequestProperty("Authorization", auth)
        }
        try {
            when (c.responseCode) {
                in 200..299 -> c.inputStream.use { it.readBytes() }.also { qaCountHttp(base, "getOk") }
                404 -> null.also { qaCountHttp(base, "getMiss") }
                401, 403 -> {
                    qaCountHttp(base, "getRefused")
                    throw RelayForbidden(c.responseCode)
                }
                429, 503 -> { qaCountHttp(base, "getFail"); throw RelayBusy(c.responseCode, RelayDoor.busyWaitMs(c.getHeaderField("Retry-After"))) }
                else -> { qaCountHttp(base, "getFail"); throw java.io.IOException("http ${c.responseCode}") }
            }
        } catch (e: java.io.IOException) {
            if (e !is RelayForbidden && e.message?.startsWith("http ") != true) qaCountHttp(base, "getFail")
            throw e
        } finally { c.disconnect() }
    }

    /** GET the closing bytes of one key (`Range: bytes=-N`). A relay that honors the range sends
     *  those (206, `partial`); an older one sends the whole body. Null = it does not hold the key. */
    internal fun relayHttpGetTail(base: String, token: String, key: String): Result<ItemKeyLookup.Tail?> =
        askRelay(base) { relayHttpGetTailOnce(base, token, key) }
    private fun relayHttpGetTailOnce(base: String, token: String, key: String): Result<ItemKeyLookup.Tail?> = runCatching {
        if (HavenOffline.enabled) throw java.io.IOException("offline (haven_no_net)")
        relayDnsGuard(base)
        val auth = httpAuth(token, "GET", key, ByteArray(0)) ?: throw java.io.IOException("cannot sign relay GET")
        val c = openRelayConn(httpKeyUrl(base, key)).apply {
            connectTimeout = connectTimeoutFor(base); readTimeout = 30000
            setRequestProperty("Authorization", auth)
            setRequestProperty("Range", "bytes=-${HistoryHandoffWire.KEY_TAIL_BYTES}")
        }
        try {
            when (val code = c.responseCode) {
                in 200..299 -> ItemKeyLookup.Tail(c.inputStream.use { it.readBytes() }, partial = code == 206)
                    .also { qaCountHttp(base, "getOk") }
                404 -> null.also { qaCountHttp(base, "getMiss") }
                401, 403 -> {
                    qaCountHttp(base, "getRefused")
                    throw RelayForbidden(code)
                }
                429, 503 -> { qaCountHttp(base, "getFail"); throw RelayBusy(code, RelayDoor.busyWaitMs(c.getHeaderField("Retry-After"))) }
                else -> { qaCountHttp(base, "getFail"); throw java.io.IOException("http $code") }
            }
        } catch (e: java.io.IOException) {
            if (e !is RelayForbidden && e.message?.startsWith("http ") != true) qaCountHttp(base, "getFail")
            throw e
        } finally { c.disconnect() }
    }

    /** HEAD one key — held or not, no body. haven-relay serves `HEAD /k/<key>` (signed like GET, method
     *  "HEAD"); 400/405/501 (an old relay or a proxy) → UNSUPPORTED and the caller falls back to GET.
     *  Apple `SharedStore.httpHead` parity. */
    internal fun relayHttpHead(base: String, token: String, key: String): MediaHolding.Head {
        if (HavenOffline.enabled) return MediaHolding.Head.UNREACHABLE
        if (runCatching { relayDnsGuard(base) }.isFailure) return MediaHolding.Head.UNREACHABLE
        val auth = httpAuth(token, "HEAD", key, ByteArray(0)) ?: return MediaHolding.Head.UNREACHABLE
        return try {
            val c = openRelayConn(httpKeyUrl(base, key)).apply {
                requestMethod = "HEAD"
                connectTimeout = connectTimeoutFor(base); readTimeout = 20000
                setRequestProperty("Authorization", auth)
            }
            try {
                when (val code = c.responseCode) {
                    in 200..299 -> MediaHolding.Head.PRESENT.also { qaCountHttp(base, "headOk") }
                    404 -> MediaHolding.Head.ABSENT.also { qaCountHttp(base, "headMiss") }
                    401, 403 -> {
                        qaCountHttp(base, "headRefused")
                        if (code == 401) noteUnverified(base)
                        MediaHolding.Head.REFUSED
                    }
                    400, 405, 501 -> MediaHolding.Head.UNSUPPORTED.also { qaCountHttp(base, "headUnsupported") }
                    else -> MediaHolding.Head.UNREACHABLE.also { qaCountHttp(base, "headFail") }
                }
            } finally { c.disconnect() }
        } catch (e: java.io.IOException) {
            qaCountHttp(base, "headFail"); MediaHolding.Head.UNREACHABLE
        }
    }

    /** Plain existence of one key (a chunk window), HEAD-first; GET only where HEAD is unsupported. */
    internal fun relayHttpExists(base: String, token: String, key: String): Boolean? =   // null: no answer to that
        when (relayHttpHead(base, token, key)) {
            MediaHolding.Head.PRESENT -> true
            MediaHolding.Head.ABSENT -> false
            MediaHolding.Head.UNSUPPORTED -> {
                qaCountHttp(base, "probeGet")
                relayHttpGet(base, token, key).fold({ it?.isNotEmpty() == true }, { null })
            }
            else -> null
        }

    /** Does the relay behind [base] hold a COMPLETE copy of [ref]? HEAD-first ([MediaHolding.probe]);
     *  each full GET (only against a relay that won't answer HEAD) counts as QA `probeGet`. */
    private suspend fun probeHttpHold(ref: String, base: String, token: String): MediaHolding.Verdict {
        val p = MediaHolding.probe(
            manifestKey = mediaKey(ref), chunkKey = { mediaChunkKey(ref, it) },
            head = { relayHttpHead(base, token, it) },
            get = { k ->
                val r = relayHttpGet(base, token, k)
                when {
                    r.exceptionOrNull() is RelayForbidden -> MediaHolding.Fetch.Refused
                    r.isFailure -> MediaHolding.Fetch.Unreachable
                    else -> r.getOrNull()?.let { MediaHolding.Fetch.Data(it) } ?: MediaHolding.Fetch.Miss
                }
            },
            chunkCount = { parseManifest(it) },
            expectChunked = ownCopyIsChunked(ref),
        )
        repeat(p.fullGets) { qaCountHttp(base, "probeGet") }
        return p.verdict
    }

    /** LIST keys under a prefix via the relay's plain-HTTP interface (`GET /l/<prefix>`). */
    internal fun relayHttpList(base: String, token: String, prefix: String): Result<List<String>> =
        relayHttpListDelta(base, token, prefix, digest = null).map { it.first ?: emptyList() }

    /** Last-seen LIST digest per `(relay node, prefix)`. Only committed once a listing's keys were
     *  fully processed — otherwise a 204 on the next poll would hide keys we still owe a GET. */
    private val mailboxListDigests = HashMap<String, String>()

    /** Drop cached LIST digests whose keys start with [nodeHex] (relay forgotten/erased) or every
     *  digest when the seen-set is reset — the next poll must re-list in full. */
    private fun invalidateListDigests(nodeHex: String? = null) {
        synchronized(mailboxListDigests) {
            if (nodeHex == null) mailboxListDigests.clear()
            else mailboxListDigests.keys.removeAll { it.startsWith("$nodeHex|") }
        }
    }

    /**
     * Delta-LIST (the radio saver, core httprelay.rs `X-Haven-List-Digest`): echo the last-seen
     * digest for this prefix and an UNCHANGED key set comes back as a bodiless 204 (`first ==
     * null`) instead of the same list again. A 200 carries the fresh keys plus the digest to echo
     * next time. A relay that doesn't speak the header simply never answers 204 and never hands us
     * a digest — today's behavior. Apple SharedStore.httpListDelta parity.
     */
    internal fun relayHttpListDelta(base: String, token: String, prefix: String,
                                   digest: String?): Result<Pair<List<String>?, String?>> =
        askRelay(base) { relayHttpListDeltaOnce(base, token, prefix, digest) }
    private fun relayHttpListDeltaOnce(base: String, token: String, prefix: String,
                                       digest: String?): Result<Pair<List<String>?, String?>> = runCatching {
        if (HavenOffline.enabled) throw java.io.IOException("offline (haven_no_net)")
        relayDnsGuard(base)
        val auth = httpAuth(token, "GET", prefix, ByteArray(0))
            ?: throw java.io.IOException("cannot sign relay LIST")
        val root = base.trimEnd('/')
        val url = "$root/l/${java.net.URLEncoder.encode(prefix, "UTF-8").replace("+", "%20")}"
        val c = openRelayConn(url).apply {
            connectTimeout = connectTimeoutFor(base); readTimeout = 30000
            setRequestProperty("Authorization", auth)
            if (!digest.isNullOrEmpty()) setRequestProperty("X-Haven-List-Digest", digest)
        }
        try {
            val respDigest = c.getHeaderField("X-Haven-List-Digest")?.trim()?.takeIf { it.isNotEmpty() }
            val code = c.responseCode
            qaCountHttp(base, if (code in 200..299) "listOk" else if (code == 401 || code == 403) "listRefused" else "listFail")
            when (code) {
                204 -> null to respDigest   // nothing new — skip the GETs
                in 200..299 -> {
                    val text = c.inputStream.bufferedReader().use { it.readText() }
                    text.lineSequence().map { it.trim() }.filter { it.isNotEmpty() }.toList() to respDigest
                }
                401, 403 -> throw RelayForbidden(code)
                429, 503 -> throw RelayBusy(code, RelayDoor.busyWaitMs(c.getHeaderField("Retry-After")))
                else -> throw java.io.IOException("http list ${c.responseCode}")
            }
        } catch (e: java.io.IOException) {
            if (e !is RelayForbidden && e.message?.startsWith("http list") != true) qaCountHttp(base, "listFail")
            throw e
        } finally { c.disconnect() }
    }

    // ---- Relay refusal self-heal (iOS SharedStore.noteRefused / healForbiddenRelays parity) ------
    //
    // Relays that have refused us since our roster last reached them. A refusal is NOT a dead
    // endpoint — it means the relay has never been told this DEVICE id belongs to our account, so
    // `blob_forbidden` denies us before it ever considers the key (audit F4 extended that gate to
    // `haven/media/`, which is why media a few days old became unreachable while fresh media, whose
    // author was usually still online to answer peer-to-peer, looked fine). Publishing the
    // account-signed roster is precisely the remedy, so record the refusal and fix the CAUSE rather
    // than backing off from a relay that is working perfectly.
    private val rosterNeeded = LinkedHashSet<String>()
    private var lastHealMs: Long = 0

    /**
     * How long a relay that keeps refusing us is left alone, and how many refusals in a row we have
     * taken from it.
     *
     * A refusal is not an outage and must not mark the relay dead — that part of the design is right.
     * But "not an outage" was read as "no backoff at all", so a relay that will NEVER authorize us
     * got hit by every mailbox put, every list, every hello, every self-sync pass, several times a
     * second, forever. On a real phone that is a hot device and a flat battery: 140 refusals in one
     * log buffer, and a Nokia 6.1 that rebooted itself mid-test.
     *
     * The self-heal cannot rescue this case either. It answers a refusal by republishing our device
     * roster — but the relay already HELD our exact roster ("1 relay(s) already hold this exact
     * roster"), because the refusal is not about the roster. The relay simply does not serve this
     * account. Asking harder cannot fix that, so the honest behaviour is to ask rarely.
     */
    private val refusedUntilMs = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val refusedStreak = java.util.concurrent.ConcurrentHashMap<String, Int>()
    private const val REFUSED_GRACE = 3          // genuine roster gaps heal within a few attempts
    private const val REFUSED_BACKOFF_MIN_MS = 30_000L
    private const val REFUSED_BACKOFF_MAX_MS = 600_000L

    private fun noteRefused(nodeHex: String, what: String) {
        synchronized(rosterNeeded) { rosterNeeded.add(nodeHex) }
        // A friend-invite relay still PENDING ENROLLMENT refuses us by design until the inviter
        // enrolls us: no streak, no stand-down (which would drop it from relaysFor for up to 10 min)
        // — just a short flat retry.
        if (absorbPendingRefusal(nodeHex)) {
            Log.i(TAG, "relay ${nodeHex.take(8)} REFUSED $what — pending enrollment; retrying in ${PendingEnrollment.RETRY_GAP_MS / 1000}s")
            return
        }
        val streak = refusedStreak.merge(nodeHex, 1) { a, b -> a + b } ?: 1
        // The first few refusals are free: that is the window in which publishing our roster
        // genuinely fixes things, and backing off early would slow down the case that DOES heal.
        if (streak >= REFUSED_GRACE) {
            val backoff = (REFUSED_BACKOFF_MIN_MS shl (streak - REFUSED_GRACE).coerceAtMost(5))
                .coerceAtMost(REFUSED_BACKOFF_MAX_MS)
            val until = System.currentTimeMillis() + backoff
            val prev = refusedUntilMs.put(nodeHex, until)
            // Log the transition, not every refusal — the spam was itself part of the cost.
            if (prev == null || prev < System.currentTimeMillis()) {
                Log.i(TAG, "relay ${nodeHex.take(8)} refused $streak× — standing down ${backoff / 1000}s " +
                    "(not an outage; it does not authorize this device)")
            }
            return
        }
        Log.i(TAG, "relay ${nodeHex.take(8)} REFUSED $what — not an outage; our device id isn't authorized there yet")
    }

    /** True while a relay is in refusal backoff — skip it rather than spending a request on a no. */
    private fun relayStoodDown(nodeHex: String): Boolean {
        val now = System.currentTimeMillis()
        if ((refusedUntilMs[nodeHex] ?: 0L) > now) return true
        // A friend-invite relay still pending enrollment that just refused us: held for the short
        // FLAT gap — every lane skips it (relaysFor) instead of re-asking on its own clock.
        return !synchronized(pendingEnrollment) { pendingEnrollment.mayAttempt(nodeHex, now) }
    }

    // ---- Pending enrollment (friend-invite relays that 403 until the inviter enrolls us) ----------
    private val pendingEnrollment = PendingEnrollment()
    /** DEBUG qa dump (`relay_backoff`): ticket relays still expected to refuse us. */
    val qaPendingEnrollment: List<String>
        get() = synchronized(pendingEnrollment) { pendingEnrollment.pendingRelays(System.currentTimeMillis()) }
    @Volatile private var pendingRetryJob: Job? = null
    @Volatile private var lastPendingTriggerMs = 0L

    private fun isForbiddenError(e: Throwable?): Boolean =
        e is RelayForbidden || e?.message?.lowercase()?.let { it.contains("forbidden") || it.contains("refused") } == true

    /** True when a refusal from [nodeHex] is the expected pending-enrollment 403 — the caller must
     *  then skip every long backoff. Schedules the short flat retry. */
    private fun absorbPendingRefusal(nodeHex: String): Boolean {
        val d = synchronized(pendingEnrollment) {
            pendingEnrollment.noteRefusal(nodeHex, System.currentTimeMillis())   // holds it for the gap
        }
        if (d !is PendingEnrollment.Decision.RetrySoon) return false
        QaStats.bump("pending_enrollment_refusals")
        if (pendingRetryJob?.isActive != true) {
            pendingRetryJob = scope.launch {
                delay(d.afterMs)
                val still = synchronized(pendingEnrollment) { pendingEnrollment.anyPending(System.currentTimeMillis()) }
                if (still) retryPendingEnrollmentUploads(emptyList(), full = false)
            }
        }
        return true
    }

    /** An authorized write landed on [nodeHex]: enrolled. Re-drive what it had refused. */
    private fun confirmEnrollment(nodeHex: String) {
        val was = synchronized(pendingEnrollment) { pendingEnrollment.confirm(nodeHex) }
        if (!was) return
        Log.i(TAG, "relay ${nodeHex.take(8)} enrollment confirmed — re-driving deferred uploads")
        scope.launch { retryPendingEnrollmentUploads(listOf(nodeHex.lowercase()), full = true) }
    }

    /** The grant arrived / the inviter announced the relay: retry now, and once more shortly after
     *  (their enroll call may land a beat after the grant). Rate-limited — announces repeat. */
    private fun triggerPendingEnrollment(relays: List<String>, reason: String) {
        val now = System.currentTimeMillis()
        val tracked = synchronized(pendingEnrollment) {
            relays.map { it.lowercase() }.filter { pendingEnrollment.isTracked(it) }
                .also { t -> t.forEach { pendingEnrollment.refresh(it, now) } }
        }
        if (tracked.isEmpty() || now - lastPendingTriggerMs < 10_000) return
        lastPendingTriggerMs = now
        synchronized(pendingEnrollment) { tracked.forEach { pendingEnrollment.releaseHold(it) } }   // re-drive must reach it
        Log.i(TAG, "pending-enrollment retry ($reason) relays=${tracked.size}")
        synchronized(refusedStreak) { tracked.forEach { refusedStreak.remove(it); refusedUntilMs.remove(it) } }
        scope.launch {
            retryPendingEnrollmentUploads(tracked, full = true)
            delay(15_000)
            retryPendingEnrollmentUploads(tracked, full = true)
        }
    }

    /** Re-drive uploads deferred by pending-enrollment refusals: persisted media backups always;
     *  with [full], also re-offer my events + media for every circle served by [relays] (content
     *  that landed on another relay is otherwise never retried on the one that refused it). */
    private suspend fun retryPendingEnrollmentUploads(relays: List<String>, full: Boolean) {
        runCatching { drainPersistedBackups() }
        if (!full || relays.isEmpty()) return
        val wanted = relays.map { it.lowercase() }.toSet()
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            if (relaysFor(c.id).any { it.lowercase() in wanted }) runCatching { backfillMailbox(c.id, eventsToo = true) }
        }
    }

    /** A relay answered us properly again — forget the refusal history entirely. */
    private fun noteRelayAccepted(nodeHex: String) {
        if (refusedStreak.remove(nodeHex) != null) refusedUntilMs.remove(nodeHex)
    }

    /** Re-publish our device roster to every relay that refused us, so the next attempt is allowed.
     *  True if anything was published (i.e. a retry is worth making). Rate-limited to 30s: a relay
     *  that refuses us for some OTHER reason must not turn every media miss into a publish storm. */
    private suspend fun healForbiddenRelays(): Boolean {
        val nodes = synchronized(rosterNeeded) {
            if (rosterNeeded.isEmpty() || System.currentTimeMillis() - lastHealMs < 30_000) return false
            // Only relays whose stand-down has EXPIRED are due for another attempt.
            //
            // This used to take every refusing relay and then clear its `refusedUntilMs` outright, on
            // the reasoning that the stand-down must not block its own remedy. But this runs every
            // 30s, so it deleted the backoff it had just armed — a 600s stand-down lasted about
            // fifteen seconds, and the device went right back to hammering a relay that will never
            // say yes. That is the phone getting hot. The remedy still gets through; it just waits
            // its turn like everything else, and each refusal makes the next wait longer.
            val due = rosterNeeded.filter { !relayStoodDown(it) }
            if (due.isEmpty()) return false
            lastHealMs = System.currentTimeMillis()
            rosterNeeded.removeAll(due.toSet())
            due
        }
        Log.i(TAG, "re-publishing device roster after refusal from [${nodes.joinToString(",") { it.take(8) }}]")
        // force: a refusal means the relay does NOT have a usable roster from us, so the
        // "already holds these bytes" skip must not suppress the very publish that fixes it.
        runCatching { publishDeviceRoster(force = true) }
        return true
    }

    /**
     * PUT one key. success = stored; failure([RelayForbidden]) = the relay is up and will take this
     * write the moment it knows this device; any other failure = unreachable. The same three-way split
     * [relayHttpGet] needs, for the mirror-image reason: a device that has never been authorized cannot
     * upload at all, and a 403 read as an outage backs off the very relay the write needs — so the blob
     * never lands, and the damage surfaces much later as a fetch that genuinely 404s. A real absence,
     * manufactured by a permissions problem. iOS SharedStore.httpPut parity.
     */
    internal fun relayHttpPut(base: String, token: String, key: String, body: ByteArray): Result<Unit> =
        askRelay(base) { relayHttpPutOnce(base, token, key, body) }
    private fun relayHttpPutOnce(base: String, token: String, key: String, body: ByteArray): Result<Unit> = runCatching {
        // haven_no_net backstop. `httpUrlsFor` already refuses, so no live caller reaches here — but
        // these three primitives are the only place our own bytes hit the relay wire, and a future
        // route built from a base and token some other way must not slip past.
        if (HavenOffline.enabled) throw java.io.IOException("offline (haven_no_net)")
        relayDnsGuard(base)
        // Digest over the EXACT bytes written below — `body` is streamed verbatim, unmodified.
        val auth = httpAuth(token, "PUT", key, body) ?: throw java.io.IOException("no device key to sign PUT")
        val c = openRelayConn(httpKeyUrl(base, key)).apply {
            requestMethod = "PUT"; doOutput = true; connectTimeout = connectTimeoutFor(base); readTimeout = QuickSend.answerMs(body.size)
            setRequestProperty("Authorization", auth)
            setRequestProperty("Content-Type", "application/octet-stream")
            setBody(body)   // the exact bytes the signature's digest covers
        }
        try {
            val code = c.responseCode
            when {
                code in 200..299 -> qaCountHttp(base, "putOk")
                code == 401 || code == 403 -> {
                    qaCountHttp(base, "putRefused")
                    throw RelayForbidden(code)
                }
                code == 429 || code == 503 -> { qaCountHttp(base, "putFail"); throw RelayBusy(code, RelayDoor.busyWaitMs(c.getHeaderField("Retry-After"))) }
                else -> { qaCountHttp(base, "putFail"); throw java.io.IOException("relay PUT HTTP $code") }
            }
        } catch (e: java.io.IOException) {
            if (e !is RelayForbidden && e.message?.startsWith("relay PUT HTTP") != true) qaCountHttp(base, "putFail")
            throw e
        } finally { c.disconnect() }
    }

    /**
     * The relay could not VERIFY our request (401) — unlike a 403, where it verified us and refused
     * a non-member. The usual cause is a token we no longer share: the operator rotated the relay's
     * `http_token`, our signatures fold in the old one, and every request is unverifiable. A roster
     * re-publish (the 403 remedy) cannot fix that, and nothing else re-learned the token — so the
     * relay stayed refused forever (e2e `multirelay`, token rotation). Fetch the relay's
     * self-published interface over iroh (not token-gated) and adopt it; the fetch is rate-limited
     * to once per relay per 5 minutes. iOS `SharedStore.noteUnverified` parity.
     */
    private fun noteUnverified(base: String) {
        val hex = relayEntries.values.firstOrNull { base in it.httpUrls }?.hex ?: return
        refreshRelayInterfaceIfNeeded(hex, force = true)
    }

    // ---- QA (DEBUG): per-relay HTTP outcomes (qa dump `relay_stats`, e2e step `multirelay`) ------

    /** Per-base-URL HTTP outcome counts. A relay's row sums its announced URLs — how the multirelay
     *  e2e tells which relay a write actually landed on, and measures a retry storm against a relay
     *  that is down. Only ever incremented in DEBUG builds. Apple SharedStore.qaCount parity. */
    private val qaHttpCounts = java.util.concurrent.ConcurrentHashMap<String, java.util.concurrent.ConcurrentHashMap<String, java.util.concurrent.atomic.AtomicInteger>>()
    private fun qaCountHttp(base: String, what: String) {
        if (!BuildConfig.DEBUG) return
        qaHttpCounts.getOrPut(base) { java.util.concurrent.ConcurrentHashMap() }
            .getOrPut(what) { java.util.concurrent.atomic.AtomicInteger() }.incrementAndGet()
    }
    private val QA_HTTP_COUNT_KEYS = listOf("putOk", "putRefused", "putFail", "getOk", "getMiss",
        "getRefused", "getFail", "listOk", "listRefused", "listFail",
        "headOk", "headMiss", "headRefused", "headUnsupported", "headFail", "probeGet")

    /** The DEBUG dump's `relay_stats` — same field names as Apple (docs/QA.md ▸ multirelay). The
     *  token is reported only as a fingerprint (first 12 hex of SHA-256), never itself. */
    fun qaRelayStats(): JSONArray {
        val out = JSONArray()
        val now = System.currentTimeMillis()
        val pending = qaPendingEnrollment.map { it.lowercase() }.toSet()
        val circleIds = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        for (e in relayEntries.values.sortedBy { it.hex }) {
            val h = relayHealth[e.hex]
            val row = JSONObject()
                .put("relay", e.hex)
                .put("name", e.name)
                .put("active", e.active)
                .put("urls", JSONArray(e.httpUrls))
                .put("urlsBad", JSONArray(e.httpUrls.filter { (httpUrlBad[it] ?: 0L) > now }))
                .put("tokenFp", if (e.httpToken.isEmpty()) "" else java.security.MessageDigest.getInstance("SHA-256")
                    .digest(e.httpToken.toByteArray()).joinToString("") { "%02x".format(it) }.take(12))
                .put("addedAtMs", e.addedAtMs)
                .put("isDefault", defaultRelayHex == e.hex)
                .put("circles", JSONArray(circleIds.filter { relaysFor(it).contains(e.hex) }))
                .put("fails", h?.fails ?: 0)
                .put("backoffUntilMs", h?.nextRetryMs ?: 0L)
                .put("backoffRemainingMs", maxOf(0L, (h?.nextRetryMs ?: 0L) - now))
                .put("reachable", h?.provenAlive(now, 120_000) ?: false)
                .put("lastSuccessMs", h?.lastSuccessMs ?: 0L)
                .put("reason", if (e.hex.lowercase() in pending) "pendingEnrollment" else if ((h?.fails ?: 0) > 0) "failure" else "")
            for (k in QA_HTTP_COUNT_KEYS) {
                row.put(k, e.httpUrls.sumOf { qaHttpCounts[it]?.get(k)?.get() ?: 0 })
            }
            out.put(row)
        }
        return out
    }

    /** PUT one media blob (chunked wire format) to a relay's HTTP interface. Three-way — see [relayHttpPut].
     *  [sealFp] identifies the bytes being sent, so an interrupted upload can resume against them and
     *  only against them; see [MediaUploadPlan] for why "the relay already has window i" is not on its
     *  own a reason to skip it. */
    internal suspend fun httpUploadMedia(e: RelayEntry, nodeHex: String, ref: String, blob: ByteArray,
                                        sealFp: String = "", force: Boolean = false): Result<Unit> {
        var last: Result<Unit> = Result.failure(java.io.IOException("relay has no usable HTTP interface"))
        for (base in httpUrlsFor(e)) {
            // HEAD, not GET: each resume question used to download the 8 MB window it asked about.
            val r = putMedia(nodeHex, ref, blob, sealFp, force, { relayHttpExists(base, e.httpToken, it) },
                { relayHttpGet(base, e.httpToken, it).getOrNull() }) { k, d ->
                relayHttpPut(base, e.httpToken, k, d)
            }
            if (r.isSuccess) return r
            last = r
            // Reachable and healthy — it just doesn't know us. Backing off here would strand our media
            // on a relay that would happily store it once authorized.
            if (r.exceptionOrNull() !is RelayForbidden) markHttpUrlBad(base)
        }
        return last
    }

    /** Mirror a sealed media blob to EVERY circle relay (HTTP first — see mediaRelaysFor). */
    // Persistent "already uploaded this blob here" ledger — content-addressed media keys never change,
    // so a confirmed upload is permanent (no staleness). Stops the every-cycle backfill from re-reading
    // + re-uploading blobs a relay already holds ("the phone constantly sends media the relay has").
    private val backedUp = HashSet<String>()
    private var backedUpLoaded = false
    private fun ensureLedger() {
        if (backedUpLoaded) return
        runCatching { backedUp.addAll(appContext.getSharedPreferences("haven.mediabackup", Context.MODE_PRIVATE).getStringSet("done", emptySet()) ?: emptySet()) }
        backedUpLoaded = true
    }
    /**
     * The backup ledger is up to 20,000 "node|ref" entries, and it was rewritten + fsynced per
     * confirmed upload (PrefsChurn: up to 10 a minute in the e2e). A lagging ledger only means a
     * destination is re-probed after a crash — the upload path is idempotent — so ≤1 write per
     * [BACKUP_LEDGER_SAVE_MS].
     */
    private fun saveBackedUpLedger(): Unit = coalescedWrite(backedUpSaves) {
        val snap = synchronized(backedUp) { HashSet(backedUp) }
        appContext.getSharedPreferences("haven.mediabackup", Context.MODE_PRIVATE).edit().putStringSet("done", snap).apply()
    }
    private const val BACKUP_LEDGER_SAVE_MS = 30_000L
    private val backedUpSaves = WriteCoalescer(BACKUP_LEDGER_SAVE_MS)

    private fun isBackedUp(node: String, ref: String): Boolean { ensureLedger(); return backedUp.contains("$node|$ref") }
    private fun markBackedUp(node: String, ref: String) {
        ensureLedger()
        if (backedUp.add("$node|$ref")) {
            while (backedUp.size > 20_000) { val it = backedUp.iterator(); it.next(); it.remove() }
            saveBackedUpLedger()
        }
    }
    /**
     * Forget every confirmation for ONE ref, so the next pass re-probes every destination instead of
     * trusting a verdict that has since turned out to be wrong.
     *
     * The ledger is otherwise write-once, which is right while a stored blob is immutable AND
     * complete — and wrong the moment one isn't. A relay copy missing chunks is never re-examined, so
     * it stays broken forever while this device keeps reporting the post as safely backed up. The
     * complement of [forgetBackedUp], which drops a whole destination rather than one ref.
     */
    /** Forget that ONE relay holds [ref] (it was found to hold only part of it). */
    private fun forgetBackedUpCopy(node: String, ref: String) {
        ensureLedger()
        if (backedUp.remove("$node|$ref")) saveBackedUpLedger()
    }

    /** Any relay ever confirmed holding [ref]. */
    private fun everUploaded(ref: String): Boolean { ensureLedger(); return synchronized(backedUp) { backedUp.any { it.endsWith("|$ref") } } }
    private fun forgetBackedUpRef(ref: String) {
        ensureLedger()
        if (backedUp.removeAll { it.endsWith("|$ref") }) {
            saveBackedUpLedger()
        }
    }

    /** Forget a relay's upload confirmations (it was forgotten/erased) so we re-mirror if it returns. */
    private fun forgetBackedUp(node: String) {
        ensureLedger()
        if (backedUp.removeAll { it.startsWith("$node|") }) {
            saveBackedUpLedger()
        }
    }

    /**
     * [force] = the 1.0.8 media-recovery path: skip every "already held?" probe and the persisted
     * ledger, and OVERWRITE the blob on every reachable destination. A blob is content-addressed +
     * write-once, so a 1.0.7 build that device-signed it froze it forever; the only cure is to
     * re-seal (now account-signed, done by the core fix) and overwrite the stored copy.
     */
    /** `reseal` seals afresh from the plaintext instead of re-sending the stored seal. `force` only
     *  bypasses the "already uploaded" ledger — it re-PUTs the SAME bytes, which repairs nothing when
     *  the thing that changed is the RECIPIENT SET. Media is sealed once and never re-sealed, so a
     *  member who joined after a blob was posted is not one of its recipients and can never open it;
     *  answering their ask with the old seal reports success while fixing nothing. */
    suspend fun uploadMedia(circleId: String, ref: String, force: Boolean = false,
                            reseal: Boolean = false, deferMirrorWhenWarm: Boolean = false, quick: Boolean = false): Boolean {
        // ULTRA-CONSTRAINED LINK: previews only, by EVERY upload path. enqueueBackup gates the queue,
        // but a friend's media-wanted ask (forced re-seal), a relay hint's promoted upload and the
        // quarantine repair call this directly — and the media-wanted path put a 330 KB original on
        // the relay while the link was forced to satellite (e2e `satellite holds back the full photo
        // (android→)`). A held non-force job stays persisted and re-runs when the link improves.
        if (!linkMayMove(ref)) {
            Log.i("MediaSync", "upload ${ref.take(12)} held — link is ultra-constrained (previews only)")
            return false
        }
        if (quick) {
            if (uploadMediaQuick(circleId, ref)) return true
            return healForbiddenRelays() && uploadMediaQuick(circleId, ref)
        }
        if (uploadMediaOnce(circleId, ref, force, reseal, deferMirrorWhenWarm)) return true
        // Nothing took the blob and at least one relay REFUSED it rather than being down: publish our
        // roster to the refusers and try once more, exactly as the Restore job does for the read side. A
        // device that has never been authorized anywhere otherwise never gets its FIRST blob up — and
        // because that upload failure is invisible, the damage surfaces much later as a fetch that
        // genuinely 404s, an absence manufactured entirely by a permissions problem.
        return healForbiddenRelays() && uploadMediaOnce(circleId, ref, force, reseal, deferMirrorWhenWarm)
    }

    /** Re-seal a blob we authored from its plaintext, and replace our at-rest copy with the new
     *  envelope. Null when we cannot (no plaintext, or too large to open in RAM on this device) —
     *  the caller then falls back to the stored seal, which is no worse than before. */
    private fun resealFromPlaintext(circleId: String, ref: String): ByteArray? {
        val plain = LocalMedia.load(circleId, ref)
        if (plain == null) {
            Log.i(TAG, "reseal ${ref.take(10)}: cannot open our own copy (missing, or too big for RAM) — sending the stored seal")
            return null
        }
        // Seals for this circle AND any other circle sharing the blob (multi-circle posts), and keeps
        // our at-rest copy consistent with what peers now hold.
        val fresh = LocalMedia.resealInPlace(circleId, ref, plain)
        if (fresh == null) {
            Log.w(TAG, "reseal ${ref.take(10)}: re-seal failed — sending the stored seal")
            return null
        }
        Log.i(TAG, "reseal ${ref.take(10)}: sealed afresh to the circle's current members (${plain.size}B plain → ${fresh.size}B)")
        return fresh
    }

    /** A file just posted: to the first relay that answers. The others get their copy from the backfill, as on Apple. Asked
     *  one after the other, each until its time was up, a small photo waited minutes behind a relay that was away. */
    private suspend fun uploadMediaQuick(circleId: String, ref: String): Boolean {
        val circleRelays = relaysFor(circleId).toSet()
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        var left = mediaRelaysFor(circleId).filter { it in circleRelays || !scopeRefused(it, circleId) }.sortedBy { it !in circleRelays }
        var more = true
        while (more && left.isNotEmpty()) {
            // Those that need no asking: my own disk, a bucket, and who has it already.
            val sure = left.filter { it == hostedHex || it.startsWith("s3:") || isBackedUp(it, ref) }
            val ask = left - sure.toSet()
            val (said, took) = if (sure.any { it != hostedHex }) emptyList<String>() to true else whoAnswers(ask, ref, circleId, circleRelays)
            val there = sure + said
            more = took
            if (there.isEmpty()) return false
            if (uploadMediaOnce(circleId, ref, only = there.toSet())) return true
            left = left - there.toSet()   // it didn't take it: then another one
        }
        return false
    }
    /** The relays of [ask] that say something now: the first that takes the file's marker, and those that answered before
     *  it. Someone else's relay only ends the wait when none of the circle's is left. True when one took it: others may
     *  not have had the time to say anything then. */
    private suspend fun whoAnswers(ask: List<String>, ref: String, circleId: String, circleRelays: Set<String>): Pair<List<String>, Boolean> {
        val own = ask.indices.filter { ask[it] in circleRelays }
        val got = QuickSend.race(scope, ask.map { n -> suspend {
            runCatching { sendSmall(n, mediaScopeKey(ref, circleId), mediaScopeBody) }.getOrDefault(Small.Unreachable)
                .also { if (it is Small.Took) markScoped(n, ref, circleId) }
        } }, QuickSend.NEXT_RELAY_MS, QuickSend.GIVE_UP_MS) { all ->
            val ready = all.filterValues { it is Small.Took }.keys
            ready.any { it in own } || (ready.isNotEmpty() && all.keys.containsAll(own))
        }
        return got.filterValues { it != Small.Unreachable }.keys.map { ask[it] } to got.values.any { it is Small.Took }
    }

    /** [only]: these destinations and no others.
     *  [deferMirrorWhenWarm] (backfill): once the probe finds a relay another device can read holding
     *  the blob, the remaining uploads are redundancy — skipped while the device is not cool enough
     *  for background mirroring; the next sweep re-offers the ref as a mirror job. */
    private suspend fun uploadMediaOnce(circleId: String, ref: String, force: Boolean = false,
                                        reseal: Boolean = false, deferMirrorWhenWarm: Boolean = false,
                                        only: Set<String>? = null): Boolean {
        // Skip entirely if every destination already has this blob (before the expensive rawSealed read).
        // Only relays that serve this circle: a relay that refused the circle's scope marker holds
        // none of its media (see mediaScopeKey).
        val circleRelays = relaysFor(circleId).toSet()
        val dests = mediaRelaysFor(circleId).filter { (it in circleRelays || !scopeRefused(it, circleId)) && (only == null || it in only) }
        // Holding the BYTES is not enough: the ref must also be authorized for THIS circle on the relay
        // (the scope marker), or a second circle sharing the blob — a multi-circle post, a reshare —
        // would find the relay "already has it" and never be scoped in.
        if (!force && dests.isNotEmpty() && dests.all { isBackedUp(it, ref) && scopeConfirmed(it, ref, circleId) }) return true
        val key = mediaKey(ref)
        val scopeKey = mediaScopeKey(ref, circleId)
        val hostedHex = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        var landed = false   // a destination holds it (probe hit) or accepted it (upload)

        // ---- Probe phase: NO blob read. The media key is content-addressed (independent of the
        // sealed bytes), so every unconfirmed destination can be asked "do you already hold it?"
        // BEFORE the full sealed file is loaded into RAM — a large video used to be re-read every
        // backfill pass just to discover every unconfirmed relay was unreachable/in backoff. Only
        // a destination that is REACHABLE and MISSING the blob justifies the read below; probe hits
        // go straight into the ledger, unreachable relays wait for a later pass.
        val uploadS3 = ArrayList<Pair<String, uniffi.haven_ffi.S3ConfigFfi>>()   // "s3:" pseudo-node → cfg
        val uploadLocal = ArrayList<String>()                                 // own hosted relay
        val uploadHttp = ArrayList<Pair<String, RelayEntry>>()                // node → HTTP interface
        val uploadDial = ArrayList<Pair<String, RelayClient>>()               // node → connected client
        for (nodeHex in dests) {
            if (!force && isBackedUp(nodeHex, ref)) {   // bytes already confirmed on this relay
                // …but another circle may still need its scope marker put there (no bytes move).
                if (!scopeConfirmed(nodeHex, ref, circleId) &&
                    !confirmScope(nodeHex, scopeKey, ref, circleId, nodeHex in circleRelays, hostedHex)) continue
                landed = true; continue
            }
            // S3-BUCKET relay: probe via the S3 FFI (relayClientFor can't dial an "s3:" pseudo-node).
            // success(bytes) = already mirrored, success(null) = reachable miss, failure = unreachable.
            if (nodeHex.startsWith("s3:")) {
                val cfg = StorageStore.s3Config(appContext) ?: continue
                if (force) { uploadS3.add(nodeHex to cfg); continue }   // overwrite, no probe
                runCatching { uniffi.haven_ffi.s3Get(cfg, key) }.onSuccess { head ->
                    // COMPLETE, not merely present — see holdsCompleteBlob.
                    val complete = holdsCompleteBlob(ref, head) { k ->
                        runCatching { uniffi.haven_ffi.s3Get(cfg, k) }.getOrNull() != null
                    }
                    if (complete) { markRelaySeen(nodeHex); markBackedUp(nodeHex, ref); landed = true }
                    else {
                        if (head != null) Log.i("MediaSync", "probe ref=${ref.take(12)} s3: manifest present but chunks INCOMPLETE — re-uploading")
                        uploadS3.add(nodeHex to cfg)
                    }
                }
                continue
            }
            // Our OWN hosted relay: the local store answers instantly (never dial/HTTP ourselves).
            if (hostedHex != null && nodeHex == hostedHex) {
                // Scope first (our own store: no gate) — our relay must not offer this ref to siblings
                // of other circles, including when it already holds it (a reshare into this circle).
                relayHost?.localPut(scopeKey, mediaScopeBody)
                markScoped(nodeHex, ref, circleId)
                // COMPLETE, not merely present — see holdsCompleteBlob. localHas answers the chunk
                // probes from the store index rather than reading an 8 MB window per question.
                val head = if (force) null else relayHost?.localGet(key)
                if (head != null && holdsCompleteBlob(ref, head) { k -> relayHost?.localHas(k) == true }) {
                    markBackedUp(nodeHex, ref); landed = true
                } else {
                    if (head != null) Log.i("MediaSync", "probe ref=${ref.take(12)} own-relay: manifest present but chunks INCOMPLETE — re-uploading")
                    uploadLocal.add(nodeHex)
                }
                continue
            }
            // Relay HTTP interface — a reachable relay is authoritative (the iroh path serves the
            // SAME store): hit → ledger, 404 → upload over HTTP; only unreachable falls to the dial.
            val entry = relayEntries[nodeHex]
            var scopedOverHttp = false
            if (entry != null) {
                // Scope the ref on this relay BEFORE anything else (probe hit or upload). A refusal
                // means the relay doesn't serve this circle: it gets none of the circle's media.
                var scopeSettled = only != null && scopeConfirmed(nodeHex, ref, circleId)   // [whoAnswers] has just left it there
                var scopeRefusedHere = false
                if (!scopeSettled) for (base in httpUrlsFor(entry)) {
                    val sr = relayHttpPut(base, entry.httpToken, scopeKey, mediaScopeBody)
                    if (sr.exceptionOrNull() is RelayForbidden) { scopeRefusedHere = true; break }
                    if (sr.isFailure) { markHttpUrlBad(base); continue }
                    scopeSettled = true
                    break
                }
                if (scopeRefusedHere) { noteScopeRefused(nodeHex, circleId, nodeHex in circleRelays); continue }
                scopedOverHttp = scopeSettled
                if (scopeSettled) markScoped(nodeHex, ref, circleId)
                if (!scopeSettled) {
                    // No HTTP door answered: the iroh dial below (same store) scopes and probes instead.
                } else if (force) {
                    // Overwrite over the HTTP interface without asking whether it's held; a mid-upload
                    // failure below falls back to the iroh dial (same store).
                    if (httpUrlsFor(entry).isNotEmpty()) { uploadHttp.add(nodeHex to entry); continue }
                } else {
                    var resolved = false
                    for (base in httpUrlsFor(entry)) {
                        // HEAD, not GET (MediaHolding.probe): the old probe downloaded the WHOLE blob —
                        // every photo, in full — just to learn "yes, it's there". COMPLETE, not merely
                        // present (see holdsCompleteBlob); paid at most once per (ref, relay): a copy
                        // that checks out goes into the ledger and is never probed again.
                        when (val v = probeHttpHold(ref, base, entry.httpToken)) {
                            // Reachable and healthy — it just doesn't know us. Backing off here would
                            // strand our media on a relay that would happily store it once authorized.
                            MediaHolding.Verdict.REFUSED -> { noteRefused(nodeHex, "media probe"); continue }
                            MediaHolding.Verdict.UNREACHABLE -> { markHttpUrlBad(base); continue }
                            MediaHolding.Verdict.COMPLETE -> { markRelaySeen(nodeHex); markBackedUp(nodeHex, ref); landed = true }
                            MediaHolding.Verdict.INCOMPLETE, MediaHolding.Verdict.ABSENT -> {
                                if (v == MediaHolding.Verdict.INCOMPLETE) Log.i("MediaSync", "probe ref=${ref.take(12)} relay=${nodeHex.take(8)}: manifest present but chunks INCOMPLETE — re-uploading")
                                uploadHttp.add(nodeHex to entry)
                            }
                        }
                        resolved = true
                        break
                    }
                    if (resolved) continue
                }
            }
            // Honors backoff — skip WITHOUT reading. Bounded: a wedged dial must not hold the
            // serialized media lane (RelayDialBound).
            val client = RelayDialBound.bounded { relayClientFor(nodeHex) } ?: continue
            if (!scopedOverHttp) {
                // No HTTP door took it, so the marker goes over the dial (same gate, same meaning).
                val sr = runCatching { client.put(scopeKey, mediaScopeBody) }
                if (sr.isFailure) {
                    if (isForbiddenError(sr.exceptionOrNull())) noteScopeRefused(nodeHex, circleId, nodeHex in circleRelays)
                    else relayFailed(nodeHex)
                    continue
                }
                markScoped(nodeHex, ref, circleId)
            }
            if (force) { uploadDial.add(nodeHex to client); continue }
            runCatching {
                if (client.has(key)) {
                    markRelayOk(nodeHex)
                    // COMPLETE, not merely present — see holdsCompleteBlob. `has` carries no bytes,
                    // so the manifest is only fetched once chunk 0 proves the blob is chunked (and
                    // the manifest key therefore tiny rather than a whole media file).
                    val head = if (client.has(mediaChunkKey(ref, 0)) || ownCopyIsChunked(ref)) client.get(key) else ByteArray(0)
                    if (holdsCompleteBlob(ref, head) { k -> client.has(k) }) {
                        markBackedUp(nodeHex, ref); landed = true
                    } else {
                        Log.i("MediaSync", "probe ref=${ref.take(12)} relay=${nodeHex.take(8)}: manifest present but chunks INCOMPLETE — re-uploading")
                        uploadDial.add(nodeHex to client)
                    }
                } else uploadDial.add(nodeHex to client)
            }.onFailure { relayFailed(nodeHex) }
        }
        if (uploadS3.isEmpty() && uploadLocal.isEmpty() && uploadHttp.isEmpty() && uploadDial.isEmpty()) return landed
        // MIRRORING WAITS FOR A COOL DEVICE: a backfill job whose probe just found a relay another
        // device can read holding the blob has only redundancy left to do (Apple backupOnce parity).
        if (deferMirrorWhenWarm && !force && !HeavyWorkMonitor.current.backgroundMirrorAllowed && isBackedUpRemote(ref)) {
            Log.i("MediaSync", "upload ${ref.take(12)}: already on a relay — mirroring deferred until the device cools [${HeavyWorkMonitor.current.reason}]")
            return true
        }

        // ---- Read the sealed blob, now known to be needed by at least one reachable destination.
        // A repair must produce NEW bytes: open our own copy and seal it again, so the fresh envelope
        // addresses the circle's CURRENT members. Re-sending rawSealed() would hand back the very
        // recipient list that already excluded the asker.
        val blob = (if (reseal) resealFromPlaintext(circleId, ref) else null)
            ?: LocalMedia.rawSealed(ref) ?: return landed
        // Identity of the exact bytes being uploaded. A destination's stored windows may only be
        // skipped if WE put them there from THESE bytes: the at-rest blob for a ref is not immutable
        // (re-storing the same plaintext, or repairing a blob that won't decrypt, re-seals it under
        // the same ref with a fresh nonce and usually an identical length), and another device of this
        // account may have uploaded the same ref from a seal of its own. Splicing across two seals
        // yields a blob of exactly the right length that decrypts to nothing — silently, and
        // permanently, since the key is content-addressed and write-once. See MediaUploadPlan.
        val fp = if (blob.size > mediaChunkBytes) MediaUploadPlan.sealFingerprint(blob) else ""
        for ((nodeHex, cfg) in uploadS3) {
            putMedia(nodeHex, ref, blob, fp, force, { k -> runCatching { uniffi.haven_ffi.s3Get(cfg, k) != null }.getOrNull() },
                { k -> runCatching { uniffi.haven_ffi.s3Get(cfg, k) }.getOrNull() }) { k, d ->
                runCatching { uniffi.haven_ffi.s3Put(cfg, k, d); Unit }
            }.onSuccess { markRelaySeen(nodeHex); markBackedUp(nodeHex, ref); landed = true }
                .onFailure { android.util.Log.d(TAG, "s3 media put failed ($nodeHex): ${it.message}") }
        }
        // Our OWN hosted relay: write straight into the local store.
        for (nodeHex in uploadLocal) {
            putMedia(nodeHex, ref, blob, fp, force, { k -> relayHost?.localGet(k) != null }, { k -> relayHost?.localGet(k) }) { k, d ->
                runCatching { relayHost?.localPut(k, d); Unit }
            }.onSuccess { markBackedUp(nodeHex, ref); landed = true }
        }
        // Relay HTTP interface — the DEFAULT cross-NAT path. Success = done for this relay
        // (the iroh path serves the same store); a mid-upload failure falls back to the iroh put.
        for ((nodeHex, entry) in uploadHttp) {
            val r = httpUploadMedia(entry, nodeHex, ref, blob, fp, force)
            if (r.isSuccess) {
                markRelaySeen(nodeHex); markBackedUp(nodeHex, ref); landed = true
                confirmEnrollment(nodeHex)
                android.util.Log.i("MediaSync", "HTTP uploaded ref=$ref to ${nodeHex.take(8)}")
                continue
            }
            if (r.exceptionOrNull() is RelayForbidden) {
                // The iroh dial goes through the SAME membership gate, so falling back to it only
                // repeats the refusal. Record it and let the heal + retry in [uploadMedia] publish
                // our roster first, so the retry is allowed.
                noteRefused(nodeHex, "media upload ${ref.take(10)}")
                continue
            }
            relayClientFor(nodeHex)?.let { uploadDial.add(nodeHex to it) }
        }
        for ((nodeHex, client) in uploadDial) {
            // `has` is an exact, cheap existence check here — no download, unlike the S3 probe.
            putMedia(nodeHex, ref, blob, fp, force, { k -> runCatching { client.has(k) }.getOrNull() }, { k -> runCatching { client.get(k) }.getOrNull() }) { k, d ->
                runCatching { client.put(k, d); Unit }
            }
                .onSuccess { markRelayOk(nodeHex); markBackedUp(nodeHex, ref); landed = true; confirmEnrollment(nodeHex) }
                .onFailure { if (!(isForbiddenError(it) && absorbPendingRefusal(nodeHex))) relayFailed(nodeHex) }
        }
        return landed
    }

    // ---- Per-circle relay scope confirmations ------------------------------------------------------
    // The blob ledger ([isBackedUp]) is per (relay, ref); the relay's scope marker is per (relay, ref,
    // circle). One blob sealed for several circles is uploaded ONCE but must be scoped into each. In
    // memory only: after a restart the first job per (ref, circle) re-puts the idempotent marker.
    private val scopedLedger: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    private fun scopeConfirmed(node: String, ref: String, circleId: String): Boolean =
        node.startsWith("s3:") || scopedLedger.contains("$node|$ref|$circleId")   // S3 has no scope gate
    private fun markScoped(node: String, ref: String, circleId: String) {
        if (scopedLedger.size > 20_000) scopedLedger.clear()
        scopedLedger.add("$node|$ref|$circleId")
    }

    /** Put [ref]'s scope marker for [circleId] on one relay that already holds the bytes. True once the
     *  marker is accepted; false when the relay refuses/doesn't answer (the caller skips the relay). */
    private suspend fun confirmScope(nodeHex: String, scopeKey: String, ref: String, circleId: String,
                             ownRelay: Boolean, hostedHex: String?): Boolean {
        if (hostedHex != null && nodeHex == hostedHex) {
            relayHost?.localPut(scopeKey, mediaScopeBody); markScoped(nodeHex, ref, circleId); return true
        }
        val entry = relayEntries[nodeHex]
        if (entry != null) {
            for (base in httpUrlsFor(entry)) {
                val sr = relayHttpPut(base, entry.httpToken, scopeKey, mediaScopeBody)
                if (sr.exceptionOrNull() is RelayForbidden) { noteScopeRefused(nodeHex, circleId, ownRelay); return false }
                if (sr.isFailure) { markHttpUrlBad(base); continue }
                markScoped(nodeHex, ref, circleId); return true
            }
        }
        val client = RelayDialBound.bounded { relayClientFor(nodeHex) } ?: return false
        val sr = runCatching { client.put(scopeKey, mediaScopeBody) }
        if (sr.isFailure) {
            if (isForbiddenError(sr.exceptionOrNull())) noteScopeRefused(nodeHex, circleId, ownRelay) else relayFailed(nodeHex)
            return false
        }
        markScoped(nodeHex, ref, circleId); return true
    }

    // ---- Resumable chunked upload (iOS SharedStore.putMediaFile parity) --------------------------
    //
    // Ask a destination which leading windows it already holds and send only the rest, so an upload
    // that keeps getting interrupted CONVERGES instead of restarting at window 0 forever. The two
    // halves of that decision — the prefix scan and the seal-fingerprint guard that keeps it from
    // silently corrupting the blob — live in [MediaUploadPlan]; read the trap described there before
    // touching any of this.

    /**
     * How far a chunked upload of a ref got on ONE destination, and from WHICH sealed bytes:
     * `"<node>|<ref>"` -> `"<sha256 of the seal>:<windows written>"`.
     *
     * Per DESTINATION, not per ref, because progress is per destination — and the fingerprint travels
     * with it because windows written from a different seal must never be counted (see
     * [MediaUploadPlan]). Persisted because the interruption this feature exists for is the app being
     * KILLED; an in-memory record would be empty exactly when the decision gets made.
     *
     * Written after each window, which is nothing beside the 8 MB PUT it follows. Losing the last
     * write or two to a kill is harmless in the only direction that matters: it UNDERSTATES progress,
     * costing a re-sent window, and can never overstate it.
     */
    private val uploadProgress = SharedCollections.map<String>()
    private var uploadProgressLoaded = false
    private fun uploadPrefs() = appContext.getSharedPreferences("haven.mediabackup", Context.MODE_PRIVATE)
    private fun ensureUploadProgress() {
        if (uploadProgressLoaded) return
        runCatching {
            for (e in uploadPrefs().getStringSet("resume", emptySet()) ?: emptySet()) {
                val i = e.lastIndexOf('=')
                if (i > 0) uploadProgress[e.substring(0, i)] = e.substring(i + 1)
            }
        }
        uploadProgressLoaded = true
    }
    /** How large a part each destination takes in time, as the last ones went. */
    private val partSpeeds = java.util.concurrent.ConcurrentHashMap<String, UploadParts>()
    /** `"<node>|<ref>|<fp>"` -> leading parts put there, and when. */
    private val partsSeen = java.util.concurrent.ConcurrentHashMap<String, Pair<Int, Long>>()
    /** Whose turn it is to upload one file to one destination, and the seal the last one put there whole. */
    private class UploadTurn { val lock = Mutex(); var users = 0; var there = "" }
    private val uploadTurns = HashMap<String, UploadTurn>()

    /** The same file twice at once (just posted, and asked for by a friend) would be cut twice, each in its own way, over the
     *  same keys: the second waits, and has nothing left to do when the first got it there. */
    private suspend fun putMedia(node: String, ref: String, blob: ByteArray, sealFp: String, force: Boolean,
                                 exists: suspend (String) -> Boolean?, get: suspend (String) -> ByteArray?,
                                 put: suspend (String, ByteArray) -> Result<Unit>): Result<Unit> {
        val name = "$node|$ref"
        val turn = synchronized(uploadTurns) { uploadTurns.getOrPut(name) { UploadTurn() }.also { it.users++ } }
        try {
            val waited = !turn.lock.tryLock()
            if (waited) turn.lock.lock()
            try {
                val fp = sealFp.ifEmpty { MediaUploadPlan.sealFingerprint(blob) }
                if (waited && !force && turn.there == fp) return Result.success(Unit)
                return putMediaNow(node, ref, blob, fp, force, exists, get, put).onSuccess { turn.there = fp }
            } finally { turn.lock.unlock() }
        } finally { synchronized(uploadTurns) { if (--turn.users == 0) uploadTurns.remove(name) } }
    }

    /**
     * Put one sealed blob on [node]: in one, or in parts and then their manifest. Parts go by how fast this destination took
     * the last ones, and an earlier try goes on where it stopped ([MediaPartsUpload]). [exists] asks for a key (null: no
     * answer), [get] reads it, [put] stores one.
     */
    private suspend fun putMediaNow(node: String, ref: String, blob: ByteArray, fp: String, force: Boolean,
                                    exists: suspend (String) -> Boolean?, get: suspend (String) -> ByteArray?,
                                    put: suspend (String, ByteArray) -> Result<Unit>): Result<Unit> {
        fun speed() = partSpeeds[node] ?: UploadParts()
        fun now() = System.nanoTime() / 1e9
        // A relay that turned it down says nothing about the way there.
        fun connection(e: Throwable) = e !is RelayForbidden && !isForbiddenError(e) && e !is kotlinx.coroutines.CancellationException
        if (speed().asOne(blob.size)) {
            val asked = now()
            val r = put(mediaKey(ref), blob)
            r.exceptionOrNull().let { e ->
                if (e == null) partSpeeds[node] = speed().landed(blob.size, now() - asked)
                else if (connection(e)) partSpeeds[node] = speed().failed(blob.size, now() - asked)
            }
            if (r.isSuccess || speed().asOne(blob.size)) return r
            Log.i("MediaSync", "${ref.take(12)}: too slow for ${blob.size} bytes at once, going on in parts")
        }
        val key = "$node|$ref|$fp"
        partsSeen.entries.removeIf { now() - it.value.second > 600 }
        ensureUploadProgress()
        val layout = if (exists(mediaKey(ref)) == true) get(mediaKey(ref))?.let(HavenKeys::manifestSizes)?.takeIf { it.sum() == blob.size } else null
        val sizes = MediaPartsUpload.send(
            blob.size, fp, force, uploadProgress["$node|$ref"]?.let(PartRecord::decode), partsSeen[key]?.first ?: 0, layout ?: emptyList(),
            speed = ::speed, learned = { partSpeeds[node] = it },
            exists = { exists(mediaChunkKey(ref, it)) },
            put = { i, from, to -> put(mediaChunkKey(ref, i), blob.copyOfRange(from, to)) },
            connection = ::connection,
            record = {
                recordUploaded(node, ref, it, blob.size)
                partsSeen[key] = it.sizes.size to now().toLong()
            },
            now = ::now, nap = { delay(it) },
        ).getOrElse { return Result.failure(it) }
        // The manifest is what makes the blob readable, so it is written last, and nothing is left to resume after it.
        return put(mediaKey(ref), makeManifest(sizes)).onSuccess { clearUploaded(node, ref); partsSeen.remove(key) }
    }

    private fun recordUploaded(node: String, ref: String, r: PartRecord, total: Int) {
        // The notice under a held post. My own relay is a local copy: its progress says nothing
        // about when friends can play the video.
        if (node != ownHostedRelayHex()) HeldPostStore.noteWindows(node, ref, r.done, total)
        ensureUploadProgress()
        val v = r.encode()
        if (uploadProgress.put("$node|$ref", v) == v) return
        // Bounded like every other durable record here. Eviction only costs a full re-upload of a
        // long-idle ref (the safe direction — see MediaUploadPlan), never correctness.
        while (uploadProgress.size > 2_000) { val it = uploadProgress.keys.iterator(); it.next(); it.remove() }
        saveUploadProgress()
    }
    /** A finished upload needs no resume record; drop it rather than let it age out of the cap. */
    private fun clearUploaded(node: String, ref: String) {
        ensureUploadProgress()
        if (uploadProgress.remove("$node|$ref") == null) return
        saveUploadProgress()
    }

    /**
     * Persist the resume records, at most once per [UPLOAD_PROGRESS_SAVE_MS]. They are recorded per
     * WINDOW, so a single video upload was dozens of whole-set (≤2,000 entries) rewrites + fsyncs in
     * seconds — every one of them a pending apply() that main drains at the next service start or
     * activity stop. A lagging record only ever under-states progress (fewer windows, or an older
     * fingerprint that no longer matches), which costs a re-send, never a skipped window
     * (MediaUploadPlan.trusted). The flush always writes the CURRENT map.
     */
    private fun saveUploadProgress(): Unit = coalescedWrite(uploadProgressSaves) {
        uploadPrefs().edit()
            .putStringSet("resume", uploadProgress.entries.map { "${it.key}=${it.value}" }.toHashSet()).apply()
    }

    /** [write] now, or once at the end of [c]'s window if one ran recently. [write] must snapshot
     *  CURRENT state when it runs, so a deferred write always carries the latest. */
    private fun coalescedWrite(c: WriteCoalescer, write: () -> Unit) {
        when (val waitMs = c.request(System.currentTimeMillis())) {
            0L -> { c.wrote(System.currentTimeMillis()); runCatching(write) }
            WriteCoalescer.ALREADY_ARMED -> Unit
            else -> {
                val gen = c.armedGeneration()
                scope.launch { delay(waitMs); if (c.takeDeferred(gen)) { c.wrote(System.currentTimeMillis()); runCatching(write) } }
            }
        }
    }
    private const val UPLOAD_PROGRESS_SAVE_MS = 10_000L
    private val uploadProgressSaves = WriteCoalescer(UPLOAD_PROGRESS_SAVE_MS)

    /**
     * Refs whose stored copy was FOUND on a relay and could not be opened — the bytes are bad, not
     * missing (see [acceptFetchedBlob]). Deliberately in-memory only: a restart, or an author who
     * re-seals and overwrites the blob, both deserve another attempt. Its whole job is to stop the
     * 20-second sweep re-downloading the same unopenable bytes forever.
     */
    private val unopenableMedia = java.util.Collections.synchronizedSet(HashSet<String>())

    /**
     * Gate a just-fetched sealed blob on it actually OPENING before we call the fetch a success.
     *
     * A relay serves opaque bytes, so "the GET returned 200" is not "the media arrived". When the
     * bytes are there and cannot be decrypted for ANY of our circles, the stored copy is BAD, not
     * missing — and until now that was a permanent, silent dead end here: the unopenable blob was
     * written to disk, [LocalMedia.has] began answering true, the ref dropped out of
     * [requestMissingMedia], and the post kept a broken placeholder forever with nothing logged.
     *
     * The most likely way a blob gets into this state is a resumed chunked upload that stitched
     * windows from two DIFFERENT seals: sealing is not byte-stable (per-recipient key material plus a
     * fresh nonce), so the result reassembles to exactly the right length and decrypts to nothing.
     * That is fixed at the source now (a seal is reused across retries), but blobs written during the
     * window are still out there.
     *
     * So: say what actually happened, drop the bad bytes rather than let them masquerade as held
     * media, and remember the ref for this session. Only the AUTHOR can really repair it — they still
     * hold the plaintext, and their forced re-seal ([maybeResealOwnMedia] / uploadMedia(force=true))
     * overwrites the stored copy — so the skip is deliberately not persisted.
     *
     * A blob we cannot JUDGE (no circles loaded yet) is kept and reported as fetched: under-claiming
     * corruption is the safe direction. iOS `SharedStore.restore`'s "found … but OPEN FAILED" branch.
     */
    private fun acceptFetchedBlob(ref: String, circleId: String? = null): Boolean {
        if (LocalMedia.has(ref) && LocalMedia.sizeOf(ref) == 0L) {
            // Nothing to judge: an empty file is a MISS, never "found but corrupt" — quarantining it
            // (persisted, with `has()` answering true) would stop every future fetch of a blob that
            // may be fine on the relay.
            LocalMedia.delete(ref)
            return false
        }
        val opens = LocalMedia.opensForAnyCircle(ref) ?: return true
        if (opens) { if (unopenableMedia.remove(ref)) saveUnopenable(); return true }
        android.util.Log.w("MediaSync",
            "media restore ${ref.take(12)}: fetched but OPEN FAILED for every circle — " +
            "QUARANTINED (bytes kept; will re-open, not re-download, once a key/roster lands)")
        // KEEP THE BYTES. "Opens for no circle I currently hold" is NOT proof the bytes are bad —
        // it is equally "I do not have that key yet", and deleting on that reading destroyed data
        // that would have opened minutes later. [onRosterLearned] already existed to retry exactly
        // this case and could never work, because the bytes it wanted to re-read were gone: all a
        // retry could do was re-download the same blob from the same relay.
        //
        // Quarantining instead makes recovery FREE (a local decrypt attempt, no network) and makes
        // the failure survivable: 46 refs on one device had each been re-downloaded on every launch,
        // failed, and re-parked, with the sweep reporting `missing=0` the whole time.
        unopenableMedia.add(ref)
        saveUnopenable()
        // ON DEMAND, and only on demand: ask the AUTHOR to re-seal this one ref. Frame 31 already
        // carries exactly this request (sealed + signed, and it rides the circle mailbox so an
        // author offline for a week gets it on their next sync), and the author side answers with
        // uploadMedia(force = true) — a FRESH seal, which is precisely what repairs a blob stitched
        // from two different seals. Nothing is re-uploaded unless a reader actually found a broken
        // copy, so a healthy fleet pays nothing.
        askAuthorToReseal(ref, circleId)
        return false
    }

    /** One re-seal ask per ref per hour: the sweep revisits a broken ref constantly, and the author
     *  should not be asked to spend an upload every time it does. */
    /** The author now REPAIRS on the first ask for a ref it has not re-sealed, rather than answering
     *  from a timer, so this no longer has to dodge their window — it only paces retries for a blob
     *  whose first repair genuinely did not help. Kept modest, and capped by RESEAL_MAX_TRIES, so a
     *  blob that will never converge cannot bill its author a full re-seal on a loop.
     *
     *  (Was 11 min to sit just outside the author's 10-minute cache: a workaround for the bug that
     *  is now fixed at the source.)
     */
    private val RESEAL_ASK_COOLDOWN_MS = 15L * 60 * 1000
    /** Probed at least once since launch — a second probe answers the same question. */
    private val probedThisSession = java.util.Collections.synchronizedSet(HashSet<String>())
    /** Probing is ONCE per ref per session, so the total cost is the size of the library, not a
     *  rate — spreading it thinner does not save work, it just delays every repair behind it. At 2
     *  per 2 minutes a 57-item library took an hour to notice its broken items; this covers it in a
     *  few minutes and then goes quiet for the rest of the session. */
    private val VERIFY_PER_SWEEP = 8
    /** Probing costs a decrypt each, so it runs on a slow cadence rather than every sweep — the
     *  library still converges, just without competing with the UI for CPU and disk. */
    private val VERIFY_SWEEP_INTERVAL_MS = 30_000L
    private var lastVerifySweepAt = 0L
    private fun verifySweepDue(): Boolean {
        val now = System.currentTimeMillis()
        if (now - lastVerifySweepAt < VERIFY_SWEEP_INTERVAL_MS) return false
        lastVerifySweepAt = now
        return true
    }
    private val resealAskedAt = HashMap<String, Long>()
    private val resealTries = HashMap<String, Int>()
    private val RESEAL_MAX_TRIES = 3
    private val resealPacing = ResealPacing()

    /**
     * The point of USE reporting a failure, which no sweep can match for accuracy: the tile tried to
     * resolve this ref and got nothing back. A blob can slip past [verifyHeldMedia] — the probe is
     * bounded, and a large legacy envelope can fail in ways the probe reports as "cannot judge" —
     * but a tile that came up empty for media we HOLD is unambiguous. Ask the author to re-seal it.
     */
    fun noteMediaUnreadable(ref: String, circleId: String) {
        if (!ready || LocalMedia.isSynthetic(ref) || !LocalMedia.has(ref)) return
        Log.w(TAG, "tile could not resolve ${ref.take(10)} though we hold it — asking the author to re-seal")
        scope.launch(Dispatchers.IO) { runCatching { askAuthorToReseal(ref, circleId) } }
    }

    private fun askAuthorToReseal(ref: String, circleId: String?) {
        val now = System.currentTimeMillis()
        synchronized(resealAskedAt) {
            val last = resealAskedAt[ref]
            if (last != null && now - last < RESEAL_ASK_COOLDOWN_MS) return
            // Global pace: a new member's whole unreadable history must not become one stampede of asks
            // at the author. A denied ask costs nothing (no try, no cooldown) — the next sweep retries.
            if (!resealPacing.tryAcquire(now)) return
            // BOUNDED. Every ask makes the AUTHOR re-read, re-seal and re-upload the whole file —
            // hundreds of MB for a video. A blob that will never converge (its author no longer
            // holds the plaintext, say) would otherwise bill them that cost every cooldown, forever,
            // on battery and data. After a few honest attempts, stop and wait for something to
            // actually change: a restart, or a new epoch/roster, both of which clear this.
            val tries = (resealTries[ref] ?: 0) + 1
            if (tries > RESEAL_MAX_TRIES) {
                if (tries == RESEAL_MAX_TRIES + 1) {
                    Log.i(TAG, "reseal ${ref.take(10)}: $RESEAL_MAX_TRIES attempts made no difference — parking it rather than re-billing the author")
                }
                resealTries[ref] = tries
                return
            }
            resealTries[ref] = tries
            resealAskedAt[ref] = now
            while (resealAskedAt.size > 500) resealAskedAt.remove(resealAskedAt.keys.first())
            while (resealTries.size > 500) resealTries.remove(resealTries.keys.first())
        }
        val circleIds = if (circleId != null) listOf(circleId)
            else runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        for (cid in circleIds) {
            val feed = runCatching { social.feed(cid, nowMs(), null) }.getOrDefault(emptyList())
            for (item in feed) {
                if (item.media.contains(ref)) {
                    // My own post: I hold the only plaintext, so there is nobody to ask — a forced
                    // re-upload from here is the repair, not a request.
                    if (item.isMe) {
                        scope.launch { runCatching { uploadMedia(cid, ref, force = true, reseal = true) } }
                        Log.i(TAG, "quarantine ${ref.take(10)}: my own post — re-sealing it myself")
                    } else {
                        requestMediaWhenAvailable(ref, cid, item.id, item.authorShort)
                    }
                    return
                }
                val cm = item.comments.firstOrNull { it.media.contains(ref) } ?: continue
                if (cm.isMe) {
                    scope.launch { runCatching { uploadMedia(cid, ref, force = true, reseal = true) } }
                } else {
                    requestMediaWhenAvailable(ref, cid, item.id, cm.authorShort)
                }
                return
            }
        }
        Log.i(TAG, "quarantine ${ref.take(10)}: no post references it — cannot identify an author to ask")
    }

    /** Persisted across restarts: re-downloading a blob that will fail to open again is pure waste,
     *  and the in-memory set meant every launch paid for all of them a second time. */
    /** Bump when a release changes what a parked ref is worth retrying. Persisting the quarantine
     *  stopped the pointless re-downloads, but it also means a ref parked by an OLDER build is never
     *  reconsidered — including after a release that can finally repair it. A repair the user can
     *  never reach is not a repair, so an upgrade empties the lot once and lets them prove
     *  themselves again; anything still broken re-parks on its next sweep at no extra cost. */
    private val quarantineEpoch = 2

    private fun loadUnopenable() {
        val seen = prefs.getInt("unopenableEpoch", 0)
        if (seen != quarantineEpoch) {
            val n = prefs.getStringSet("unopenableMedia", emptySet())?.size ?: 0
            prefs.edit().remove("unopenableMedia").putInt("unopenableEpoch", quarantineEpoch).apply()
            if (n > 0) Log.i(TAG, "quarantine: cleared $n parked ref(s) for the new repair path — they get one more try")
            return
        }
        val saved = prefs.getStringSet("unopenableMedia", emptySet()) ?: return
        // A parked ref whose held "copy" is 0 bytes was never a bad blob — it is an empty relay body
        // or a read that raced a truncating write (fixed now). Drop the empty file and the park, so
        // the ordinary sweep fetches the real bytes instead of skipping the ref forever.
        val empty = saved.filter { LocalMedia.has(it) && LocalMedia.sizeOf(it) == 0L }
        for (r in empty) LocalMedia.delete(r)
        unopenableMedia.addAll(saved - empty.toSet())
        if (empty.isNotEmpty()) {
            saveUnopenable()
            Log.i(TAG, "quarantine: released ${empty.size} parked ref(s) holding an EMPTY copy — they re-fetch")
        }
    }
    private fun saveUnopenable() {
        prefs.edit().putStringSet("unopenableMedia", snapshotOf(unopenableMedia)).apply()
    }

    /**
     * Re-attempt the OPEN (never the download) for every quarantined ref. Cheap and local: the bytes
     * are already here, so a key we have since learned turns a broken tile into a working one with
     * no network at all. A ref whose bytes have gone missing is un-parked so the normal sweep can
     * fetch it again; genuinely corrupt bytes just fail and stay parked.
     */
    /** Refs already verified openable — never re-tested. */
    private val verifiedOpen = java.util.Collections.synchronizedSet(HashSet<String>())
    private var verifyCursor = 0

    /**
     * HELD is not the same as READABLE, and only one of those is what a user sees.
     *
     * `LocalMedia.has(ref)` answers "the bytes are on disk", so a blob we hold but cannot open is
     * excluded from the missing sweep AND from every repair path — which is exactly how a device
     * sat at `missing=0` while showing 23 broken tiles. Media is sealed once to a fixed recipient
     * list and never re-sealed, so a member who joined after a post can never open its media: the
     * bytes arrive perfectly and decrypt to nothing, forever, with nothing reporting it.
     *
     * So: actually TEST a few held refs each sweep, and ask the author to re-seal the ones that fail.
     * Bounded to [VERIFY_PER_SWEEP] because an open attempt is real crypto over real bytes; a pass
     * costs a few refs and the whole library converges over a handful of sweeps.
     */
    private fun verifyHeldMedia() {
        val refs = ArrayList<Pair<String, String>>()   // ref → circleId
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            for (item in runCatching { social.feed(c.id, nowMs(), null) }.getOrDefault(emptyList())) {
                for (r in item.media) {
                    if (LocalMedia.isSynthetic(r) || verifiedOpen.contains(r) || !LocalMedia.has(r)) continue
                    // Big blobs are probed too — skipping them by size switched off repair for
                    // precisely the files still broken (the videos), which is the opposite of the
                    // goal. The cost is controlled by probing each ref at most ONCE per session
                    // instead: one decrypt answers the question, and re-asking it every sweep is
                    // what made this expensive, not the file size.
                    if (probedThisSession.contains(r)) continue
                    refs.add(r to c.id)
                }
            }
        }
        if (refs.isEmpty()) return
        Log.i(TAG, "verify sweep: ${refs.size} held ref(s) not yet probed this session")
        if (verifyCursor >= refs.size) verifyCursor = 0
        var tested = 0
        while (tested < VERIFY_PER_SWEEP && verifyCursor < refs.size) {
            val (ref, cid) = refs[verifyCursor]; verifyCursor++; tested++
            probedThisSession.add(ref)
            when (LocalMedia.opensForAnyCircle(ref)) {
                true -> verifiedOpen.add(ref)
                false -> {
                    // Say WHICH stage refuses it. A bare "did not open" is what made this take all night.
                    val why = runCatching {
                        val sealed = LocalMedia.rawSealed(ref)
                        if (sealed == null) "too-big-to-read-in-ram"
                        else social.mediaOpenDiagnosis(cid, sealed)
                    }.getOrElse { "diag-failed: ${it.message}" }
                    Log.w(TAG, "held-but-unreadable ${ref.take(10)} — $why")
                    askAuthorToReseal(ref, cid)
                }
                null -> {}   // cannot judge yet (no circles loaded / bytes vanished) — try again later
            }
        }
    }

    private fun retryParkedOpens() {
        val parked = synchronized(unopenableMedia) { unopenableMedia.toList() }
        if (parked.isEmpty()) return
        var opened = 0
        var regone = 0
        for (r in parked) {
            // A 0-byte "copy" quarantined by an older build (an empty relay body, or a read that raced
            // a truncating write): drop it and un-park, so the ordinary sweep fetches the real blob.
            if (LocalMedia.has(r) && LocalMedia.sizeOf(r) == 0L) {
                LocalMedia.delete(r); unopenableMedia.remove(r); regone++; continue
            }
            val verdict = LocalMedia.opensForAnyCircle(r)
            if (verdict == true) { unopenableMedia.remove(r); opened++ }
            else if (verdict == null && !LocalMedia.has(r)) { unopenableMedia.remove(r); regone++ }
        }
        if (opened > 0 || regone > 0) {
            saveUnopenable()
            Log.i(TAG, "quarantine retry: $opened now open, $regone lost their bytes (will re-fetch), ${unopenableMedia.size} still parked")
        }
    }

    /** Refs whose last relay fetch ended with at least one relay UNREACHABLE (parked door, dial timeout) and none
     *  answering a real "not here" — see [NoRelayMediaPolicy.unreachableRetryDelayMs]. */
    private val fetchUnreachable = java.util.Collections.newSetFromMap(java.util.concurrent.ConcurrentHashMap<String, Boolean>())
    private val fetchRealMiss = java.util.Collections.newSetFromMap(java.util.concurrent.ConcurrentHashMap<String, Boolean>())
    private val unreachableRetries = java.util.concurrent.ConcurrentHashMap<String, Int>()

    /** The relay (node hex / `s3:` id) whose COMPLETE copy [fetchMediaFromRelay] just reassembled, per ref. */
    private val fetchedFrom = java.util.concurrent.ConcurrentHashMap<String, String>()

    /** Single-flight set behind [fetchAndAccept], keyed by storage id (prefix-insensitive:
     *  `img_abc` and `abc` land in the same file, so they would race just the same). */
    private val relayFetchFlights = SingleFlight<Boolean>()

    /**
     * Relay-fetch [ref] (healing a refusal once), open-check it, and — only when it opened — record
     * the relay it came from as HOLDING it. Without that record the 2-minute backfill treated a blob
     * just downloaded from relay X as unbacked and probed X for it again with a full GET (then re-sealed
     * it for every other relay): the rc.3 "hot after Load history from your relays" report.
     *
     * SINGLE-FLIGHT per ref: the serialized media lane and the relay-history resync both fetch media,
     * and nothing kept them off the same ref at the same time — two downloads into one file is the race
     * that quarantined good blobs (desktop 85dd646b). A caller that finds a fetch of this ref already
     * running waits for it and shares its answer (which also keeps [fetchedFrom] per-ref unambiguous).
     */
    private suspend fun fetchAndAccept(circleId: String, ref: String): Boolean =
        relayFetchFlights.run(LocalMedia.bareId(ref)) {
            fetchedFrom.remove(ref)
            val fetched = fetchMediaFromRelay(circleId, ref) ||
                (healForbiddenRelays() && fetchMediaFromRelay(circleId, ref))
            val opened = fetched && acceptFetchedBlob(ref, circleId)
            MediaHolding.holderToRecord(fetchedFrom.remove(ref), complete = fetched, opened = opened)
                ?.let { markBackedUp(it, ref) }
            opened
        }

    internal suspend fun fetchMediaFromRelay(circleId: String, ref: String): Boolean {
        if (!MediaRefSafety.isSafe(ref)) return false
        val key = mediaKey(ref)   // "haven/media/<ref>" — matches the iOS S3 upload key
        val relays = mediaRelaysFor(circleId)   // S3/HTTP first (default), iroh blob = fast-path
        val mineId = runCatching { node?.nodeIdHex() ?: social.myNodeHex() }.getOrNull()?.take(12)
        android.util.Log.i("MediaSync", "fetch ref=$ref circle=$circleId relays=${relays.map { it.take(12) }} mine=$mineId")
        fetchUnreachable.remove(ref); fetchRealMiss.remove(ref)
        // Try each relay in turn; the first that has the (manifest or) blob wins (graceful fallback).
        for (nodeHex in relays) {
            // S3-BUCKET relay: fetch via the S3 FFI. relayClientFor can't dial an "s3:" pseudo-node, so
            // WITHOUT this branch media stored in S3 was NEVER fetched per-ref — the mailbox poll has an
            // S3 branch (so posts synced) but this media fetch did not, so videos + large photos that
            // can't inline never arrived. THE "posts sync but recent videos won't play on Android" bug.
            if (nodeHex.startsWith("s3:")) {
                val cfg = StorageStore.s3Config(appContext) ?: continue
                val head = runCatching { uniffi.haven_ffi.s3Get(cfg, key) }.getOrNull()?.takeIf { it.isNotEmpty() } ?: continue
                val ok = reassembleInto(ref, head) { i -> runCatching { uniffi.haven_ffi.s3Get(cfg, mediaChunkKey(ref, i)) }.getOrNull() }
                if (!ok) continue
                markRelaySeen(nodeHex)
                fetchedFrom[ref] = nodeHex   // complete: reassembleInto succeeded from this source
                android.util.Log.i("MediaSync", "S3 fetched ref=$ref headBytes=${head.size}")
                return true
            }
            // Relay HTTP interface — the DEFAULT cross-NAT path. A reachable relay that answers 404
            // is a real MISS: the iroh blob path serves the SAME store, so skip the doomed ~30s dial
            // for this relay and move on. Only an UNREACHABLE URL falls through to the iroh dial.
            val entry = relayEntries[nodeHex]
            val httpBases = entry?.let { httpUrlsFor(it) } ?: emptyList()
            var httpMiss = false
            var httpDone = false
            for (base in httpBases) {
                val r = relayHttpGet(base, entry!!.httpToken, key)
                // A REFUSAL is not a miss and not an outage: never markHttpUrlBad (the relay is
                // healthy) and never set httpMiss (or the iroh fallback below is skipped too and a
                // permissions failure is laundered into "nobody has it").
                if (r.exceptionOrNull() is RelayForbidden) {
                    noteRefused(nodeHex, "media fetch ${ref.take(10)}")
                    // A 403 proves something IS answering as a relay behind this hostname, so the
                    // base is alive even though this request was refused.
                    noteFabricBaseAlive(base)
                    // ...but we hold a bearer token that should not be refused, so also re-read the
                    // interface doc over iroh in case the token/URL pair moved on.
                    refreshRelayInterfaceIfNeeded(nodeHex, force = true)
                    continue
                }
                if (r.isFailure) {
                    android.util.Log.i("MediaSync", "  http $base unreachable (${r.exceptionOrNull()?.message})")
                    markHttpUrlBad(base)
                    fetchUnreachable.add(ref)
                    // Unreachable front door == unreachable DERP: it is the same hostname. Let the
                    // fabric fall back to n0 rather than staying pinned to a host that is gone.
                    noteFabricBaseDead(base)
                    continue
                }
                val head = r.getOrNull()
                if (head == null) {
                    // A 404 is ambiguous: either this relay genuinely lacks the blob, or the
                    // hostname was rotated away and the tunnel provider is 404ing EVERYTHING at a
                    // name that no longer routes anywhere. Distinguish by asking for a key the
                    // relay always serves — if its own interface doc is missing too, we are not
                    // talking to the relay at all.
                    // One proof of life covers every miss in the next minute — a fresh device's doomed
                    // backlog otherwise paid this second round-trip per ref ([AliveProbeCache]).
                    if (!baseAliveProbes.recentlyAlive(base)) {
                        val iface = relayHttpGet(base, entry.httpToken, "haven/relay/__interface__")
                        if (iface.isSuccess && iface.getOrNull() != null) { noteFabricBaseAlive(base); baseAliveProbes.noteAlive(base) }
                        else if (iface.exceptionOrNull() !is RelayForbidden) { baseAliveProbes.forget(base); noteFabricBaseDead(base) }
                    }
                    refreshRelayInterfaceIfNeeded(nodeHex, force = true)
                    httpMiss = true; fetchRealMiss.add(ref); break
                }
                val ok = reassembleInto(ref, head) { i ->
                    giveWayToWatched(circleId, ref)
                    // One lost piece is worth one more try before the whole relay is given up for this file.
                    relayHttpGet(base, entry.httpToken, mediaChunkKey(ref, i)).let { first ->
                        if (first.isSuccess || first.exceptionOrNull() is RelayForbidden) first
                        else { delay(1_000); relayHttpGet(base, entry.httpToken, mediaChunkKey(ref, i)) }
                    }.getOrNull()
                }
                // The first part is there and a later one did not come: ask again soon, from where it stopped.
                if (!ok) { fetchUnreachable.add(ref); continue }
                markRelaySeen(nodeHex)
                fetchedFrom[ref] = nodeHex
                android.util.Log.i("MediaSync", "HTTP fetched ref=$ref via $base headBytes=${head.size}")
                httpDone = true
                break
            }
            if (httpDone) return true
            if (httpMiss) { android.util.Log.i("MediaSync", "  node=${nodeHex.take(12)} http MISS — skipping iroh dial"); continue }
            // BOUNDED: this runs on the serialized media lane, so an unbounded dial/GET stalls every
            // restore AND upload behind it (RelayDialBound).
            val client = RelayDialBound.bounded { relayClientFor(nodeHex) }
            if (client == null) { android.util.Log.i("MediaSync", "  node=${nodeHex.take(12)} client=NULL (self-dial guard / backoff / connect-fail / timeout)"); fetchUnreachable.add(ref); continue }
            val head = RelayDialBound.bounded { client.get(key) }
            android.util.Log.i("MediaSync", "  node=${nodeHex.take(12)} got=${head?.size ?: -1}")
            if (head == null) { relayFailed(nodeHex); fetchUnreachable.add(ref); continue }
            if (head.isEmpty()) { fetchRealMiss.add(ref); continue }   // an empty body is a miss, not a stored copy (and not an outage)
            val ok = reassembleInto(ref, head) { i -> runCatching { client.get(mediaChunkKey(ref, i)) }.getOrNull() }
            if (!ok) { relayFailed(nodeHex); continue }
            markRelayOk(nodeHex)
            fetchedFrom[ref] = nodeHex
            return true
        }
        // Say WHICH it was. Reporting a permissions failure as absence is what made this read as data
        // loss for days — the blob was on the relay the whole time and the device simply wasn't
        // allowed to ask for it.
        if (synchronized(rosterNeeded) { rosterNeeded.isEmpty() }) {
            android.util.Log.i("MediaSync", "fetch ref=$ref NOT FOUND — no relay served it" +
                if (NoRelayMediaPolicy.relaysAnsweredEmpty(relays.size)) "" else " (no relay known for this circle — none asked)")
            // Honest placeholder state: the relays answered and none holds it — we are waiting on
            // the SENDER to put it (back) up, which is a different thing from "downloading" or
            // "gone forever" (Apple noteMediaMissingOnRelays parity). With NO relay known nothing
            // answered, so say nothing: the placeholder keeps its spinner and the peer ask / relay
            // learning ([NoRelayMediaPolicy]) get the chance to resolve it.
            if (NoRelayMediaPolicy.relaysAnsweredEmpty(relays.size)) noteMediaMissingOnRelays(ref)
            else noteMediaFindingRelay(ref)
            // A full miss is ALSO the signature of a relay whose HTTP front door we can't use
            // (rotated tunnel / never learned): the blob may sit on a relay we only failed to
            // ASK properly. Try to fetch each dest relay's self-published interface over iroh —
            // if one lands, the retry path finds the blob and the URL gets re-announced.
            // (s3: pseudo-relays and our own hosted node are skipped inside.)
            for (hex in relays) refreshRelayInterfaceIfNeeded(hex)
        } else {
            android.util.Log.i("MediaSync", "fetch ref=$ref REFUSED by ${synchronized(rosterNeeded) { rosterNeeded.size }} relay(s) — not missing; re-publishing our roster so the retry is allowed")
        }
        return false
    }

    // ---- Resumable chunked relay restore (.part bookkeeping; Apple SharedStore parity) ----------
    //
    // A chunked relay download used to be all-or-nothing: any chunk miss threw the temp file away,
    // so a 600 MB video over a flaky tunnel restarted from chunk 0 every retry — the mirror image
    // of the upload-resume problem (frame-33 peer resume already fixed the peer path). Chunks are
    // fetched IN ORDER and appended, so resume state is just "how many leading chunks are in the
    // .part file", persisted in a sidecar next to it. The manifest's chunk count keys validity: a
    // count mismatch (a different seal uploaded meanwhile) discards the partial.

    private fun restorePartsDir(): File =
        File(appContext.filesDir, "relay-parts").apply { mkdirs() }
    private fun restorePartFile(ref: String): File {
        val safe = MessageDigest.getInstance("SHA-256").digest(ref.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }.take(32)
        return File(restorePartsDir(), "$safe.part")
    }
    private fun restoreMetaFile(ref: String): File = File(restorePartFile(ref).path + ".meta")
    /**
     * Identity of the exact sealed bytes a manifest describes.
     *
     * Two seals of the SAME media are not byte-identical — the envelope carries per-recipient key
     * material and a fresh nonce — and their chunk COUNT is normally identical, so the count cannot
     * tell them apart. A partial built from one seal must never be continued from another: the result
     * reassembles to a plausible length and decrypts to nothing. (Observed on Apple: windows 0-2 from
     * one relay's seal plus 3-4 from another's produced 40,352,062 bytes against a manifest declaring
     * 40,342,326, and failed to open for every circle.) The manifest encodes the per-window sizes and
     * the total, so hashing it distinguishes the seals. Mirror of iOS `SharedStore.manifestFingerprint`
     * and desktop `manifest_fingerprint`.
     */
    private fun manifestFingerprint(head: ByteArray): String = HavenKeys.manifestFingerprint(head)

    /**
     * Leading chunks of THIS seal already in the .part file. [fp] is what makes that "of this seal"
     * rather than merely "of something with the same number of windows" — see [manifestFingerprint].
     * A sidecar written by an older build carries no fingerprint and so fails the match and restarts,
     * which is the safe direction.
     */
    private fun loadRestorePart(ref: String, chunks: Int, fp: String): Int = runCatching {
        val meta = restoreMetaFile(ref).takeIf { it.exists() }?.readText()?.trim() ?: return 0
        val parts = meta.split(':')
        val c = parts.getOrNull(0)?.toIntOrNull()
        val got = parts.getOrNull(1)?.toIntOrNull()
        val recordedFp = parts.getOrNull(2) ?: ""
        if (c != chunks || recordedFp != fp || got == null || got <= 0 || got > chunks) return 0
        if (!restorePartFile(ref).exists()) return 0
        got
    }.getOrDefault(0)
    private fun saveRestorePart(ref: String, chunks: Int, got: Int, fp: String) {
        runCatching { restoreMetaFile(ref).writeText("$chunks:$got:$fp") }
    }
    private fun clearRestorePart(ref: String) {
        runCatching { restorePartFile(ref).delete() }
        runCatching { restoreMetaFile(ref).delete() }
    }
    /** Reclaim abandoned partials (untouched > 7 days) — cheap, once per process. */
    @Volatile private var sweptRestoreParts = false
    private fun sweepRestorePartsOnce() {
        if (sweptRestoreParts) return
        sweptRestoreParts = true
        scope.launch {
            runCatching {
                val cutoff = System.currentTimeMillis() - 7L * 86_400_000
                restorePartsDir().listFiles()?.forEach { if (it.lastModified() < cutoff) it.delete() }
            }
        }
    }

    /**
     * Persist a fetched media [head] for [ref]. If [head] is a chunk manifest, fetch each chunk via
     * [getChunk] and APPEND it to a PERSISTENT .part file on disk (streaming — the full sealed blob
     * is never held in RAM), then adopt it. Otherwise [head] IS the sealed blob (legacy/small).
     * RESUMABLE: the sidecar records how many leading chunks landed, so a retry after a mid-download
     * failure fetches only the missing chunks instead of restarting a multi-hundred-MB pull.
     * Returns false on any missing chunk so the caller can try the next relay (the partial is KEPT).
     */
    internal suspend fun reassembleInto(ref: String, head: ByteArray, getChunk: suspend (Int) -> ByteArray?): Boolean {
        val count = parseManifest(head)
        // An EMPTY body (or a failed local write) is a miss — the caller moves on to the next source
        // instead of leaving a 0-byte file that "opens for no circle" and gets quarantined.
        if (count == null) return LocalMedia.writeRawSealed(ref, head)
        sweepRestorePartsOnce()
        // Every window of this reassembly must come from ONE seal — see [manifestFingerprint]. The
        // caller retries against the NEXT relay's own head on failure, and a fingerprint mismatch
        // restarts the partial rather than silently splicing two envelopes together.
        val fp = manifestFingerprint(head)
        val part = restorePartFile(ref)
        var have = loadRestorePart(ref, count, fp)
        if (have == 0) {
            // No (valid) partial — start fresh.
            runCatching { part.delete() }
            runCatching { part.createNewFile() }
        } else {
            android.util.Log.i("MediaSync", "reassemble ref=$ref resuming at chunk $have/$count")
        }
        for (i in have until count) {
            val chunk = getChunk(i)?.takeIf { it.isNotEmpty() }
            if (chunk == null || !LocalMedia.appendSealedPart(part, chunk)) {
                // KEEP the partial + sidecar — the next attempt resumes from `have`. The i/n stays
                // too (those chunks ARE held); the watchdog lowers the spinner if nothing follows.
                android.util.Log.i("MediaSync", "reassemble ref=$ref STALLED at chunk $i/$count — partial kept for resume")
                return false
            }
            have = i + 1
            saveRestorePart(ref, count, have, fp)
            restoreMark[ref] = have
            noteRestoreProgress(ref, have, count)   // honest i/n for the placeholder
        }
        clearRestoreProgress(ref)
        val ok = LocalMedia.adoptSealedPart(ref, part)
        clearRestorePart(ref)
        android.util.Log.i("MediaSync", "reassemble ref=$ref chunks=$count adopted=$ok")
        return ok
    }

    /** Refs whose relay backup a direct ask has already prompted us to re-check. */
    private val backupReverifiedAt = LinkedHashMap<String, Long>()

    /**
     * A peer asked us DIRECTLY for a blob we hold — meaning they could not fetch it from any relay we
     * share. That is the only signal in the system that a STORED copy has gone bad, and until now
     * nothing listened to it: the backup ledger is write-once, so a relay copy that is missing chunks
     * stays missing forever while this device goes on showing the post as safely backed up.
     *
     * Throttled to once an hour per ref — an unreachable peer re-asks on a timer, and a re-verify must
     * never become a re-upload storm. Deliberately NOT `force`: this is a probe, and it re-uploads
     * only the windows a destination actually turns out to lack (see [holdsCompleteBlob]).
     * Apple parity: `FeedStore.reverifyBackupAfterDirectAsk`.
     */
    private fun reverifyBackupAfterDirectAsk(ref: String) {
        if (LocalMedia.isSynthetic(ref)) return
        // Already queued / uploading: the probe would only race the upload about to settle it. And a
        // probe is a relay round-trip plus a possible re-upload — heavy I/O the call / thermal /
        // power-save gate defers like the rest (Apple parity).
        if (hasPendingBackup(ref) || HeavyWorkMonitor.current.suspendHeavyIO) return
        // `System.currentTimeMillis()`, not `nowMs()` — the latter is ULong (it feeds the FFI's
        // timestamps); this is a plain wall-clock throttle, like `mediaServedAt`.
        val now = System.currentTimeMillis()
        synchronized(backupReverifiedAt) {
            val at = backupReverifiedAt[ref]
            if (at != null && now - at < 3_600_000L) return
            backupReverifiedAt[ref] = now
            while (backupReverifiedAt.size > 2_000) {
                val it = backupReverifiedAt.iterator(); it.next(); it.remove()
            }
        }
        val circleId = runCatching {
            social.circles().firstOrNull { c ->
                social.feed(c.id, nowMs(), null).any { item ->
                    item.media.contains(ref) || item.comments.any { it.media.contains(ref) }
                }
            }?.id
        }.getOrNull() ?: return
        forgetBackedUpRef(ref)   // the verdict we're re-testing
        Log.i("MediaSync", "media REQ ${ref.take(10)}: asked directly for media we backed up — re-probing its relay copies")
        enqueueBackup(circleId, ref)
    }

    /** Frame 3: [hex64 requester][ref]. If we hold the bytes, stream them back as sealed chunks. */
    private fun handleMediaRequest(body: ByteArray, viaNearby: Boolean) {
        if (body.size <= 64) return
        val requester = String(body.copyOfRange(0, 64), Charsets.UTF_8)
        if (requester.length != 64) return
        val ref = String(body.copyOfRange(64, body.size), Charsets.UTF_8)
        if (!MediaRefSafety.isSafe(ref) || !LocalMedia.has(ref)) return
        relayFirstServe(ref, requester, resume = null, viaNearby = viaNearby)
    }

    // ---- Relay-first serving (Apple FeedStore.relayFirstServe parity) ---------------------------

    /** Relay hints (frame 32) sent per "ref|requester": (count, window start ms). */
    private val RELAY_HINT_WINDOW_MS = 30 * 60_000L
    private val relayHints = RelayHintBudget(RELAY_HINT_WINDOW_MS, HeavyWorkPolicy.MAX_RELAY_HINTS)
    /** Requesters waiting for OUR upload of a ref to land: ref → (requester → circleId). */
    private val hintOnUpload = HashMap<String, HashMap<String, String>>()
    /** ref → circle, for refs we have been asked to serve (the feed walk is not free). */
    private val serveCircleCache = object : LinkedHashMap<String, String>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?) = size > 1000
    }

    private fun relayHintCount(ref: String, requester: String): Int = relayHints.count(ref, requester)

    /** Record one hint; false once the per-window budget is spent (the caller stays quiet). */
    private fun noteRelayHint(ref: String, requester: String): Boolean = relayHints.note(ref, requester)

    /** ref → what it is to its post (QA attribution of direct serves, `relay_first`). */
    private val serveRoleCache = object : LinkedHashMap<String, String>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?) = size > 1000
    }

    /** The circle whose feed carries [ref] — COMPANIONS included ([MediaVariants.role]): a thumb or
     *  preview is named only inside its marker, and a serve that finds no circle assumes no relay and
     *  streams. Falls back to the circle a queued relay upload of [ref] is headed for. */
    private fun circleOfRef(ref: String): String? {
        synchronized(serveCircleCache) { serveCircleCache[ref] }?.let { return it }
        var role: String? = null
        val found = runCatching {
            social.circles().firstOrNull { c ->
                social.feed(c.id, nowMs(), null).any { item ->
                    role = MediaVariants.role(ref, item.media)
                        ?: item.comments.firstNotNullOfOrNull { MediaVariants.role(ref, it.media) }
                    role != null
                }
            }?.id
        }.getOrNull() ?: pendingBackupCircle(ref) ?: return null
        synchronized(serveCircleCache) {
            serveCircleCache[ref] = found
            role?.let { serveRoleCache[ref] = it }
        }
        return found
    }

    /** Confirmed (ledger) on a relay OTHER than the one this device hosts in-process. */
    private fun isBackedUpRemote(ref: String): Boolean {
        ensureLedger()
        val own = ownHostedRelayHex()
        return synchronized(backedUp) {
            backedUp.any { it.endsWith("|$ref") && (own.isEmpty() || !it.startsWith("$own|")) }
        }
    }

    /**
     * The serving half of "the relay is the media path" ([HeavyWorkPolicy.decideServe]). A friend
     * asking for a blob a relay holds — or that our own upload is about to put there — is pointed at
     * the relay (frame 32) instead of being streamed a KEM-sealed chunk at a time from this phone.
     * Friends are streamed only when the circle has NO relay (or after [HeavyWorkPolicy.MAX_RELAY_HINTS]
     * hints), and never during a call, in Battery Saver, or warm. [resume] = a frame-33 bitmap ask.
     */
    private fun relayFirstServe(ref: String, requester: String, resume: MediaResume.Request?, viaNearby: Boolean) {
        scope.launch(Dispatchers.IO) {
            val cond = HeavyWorkMonitor.refresh()
            val own = runCatching { social.myNodeHex() }.getOrNull() == requester
            if (!own) QaStats.bump("media_requests_from_friends")
            val cid = if (own) null else circleOfRef(ref)
            // A friend here must be a contact AND a member of the ref's circle. My own device is
            // answered over the local link when that is how it asked.
            val nearbyFriend = cid != null && isNearbyFriend(requester) &&
                runCatching { social.contactNodeIds(cid) }.getOrDefault(emptyList())
                    .any { it.equals(requester, ignoreCase = true) }
            val toNearby = nearbyFriend || (own && viaNearby && nearbyLink.isConnected(requester))
            // The upload gate covers the backup queue and nothing else: a peer that simply asks came
            // through here and got whatever was on disk (the fleet saw a 500 KB original cross a
            // satellite link). The requester re-asks once the constraint clears. A resume is gated
            // too: it is a serve, and its relay-first branch can promote the full upload.
            if (!toNearby && !linkMayMove(ref)) {
                Log.i(TAG, "media REQ ${ref.take(12)} — refused, link is ultra-constrained")
                return@launch
            }
            val req = HeavyWorkPolicy.ServeRequest(
                isOwnDevice = own,
                isHandoffTarget = own && !HistoryHandoff.shared?.handoffTargets.isNullOrEmpty(),
                onRelay = isBackedUpRemote(ref),
                uploadPending = hasPendingBackup(ref),
                uploadStalled = ref in stalledBackups,
                circleHasRelay = cid?.let { relaysFor(it).isNotEmpty() } ?: false,
                hintsAlreadySent = relayHintCount(ref, requester),
                requesterNearby = nearbyFriend,
            )
            val verdict = HeavyWorkPolicy.decideServe(req, cond)
            if (verdict is HeavyWorkPolicy.ServeDecision.Stream && !own && BuildConfig.DEBUG) {
                // WHICH blobs still stream to friends, and why — so a red `relayfirst` names its cause.
                val role = synchronized(serveCircleCache) { serveRoleCache[ref] } ?: if (cid == null) "unresolved" else "cached"
                QaStats.directServe(ref, role, HeavyWorkPolicy.streamReason(req, circleKnown = cid != null))
            }
            when (verdict) {
                is HeavyWorkPolicy.ServeDecision.Stream -> {
                    // They came to US for bytes we believe are backed up — so no relay served them.
                    // That is a signal about our own backup copy (see reverifyBackupAfterDirectAsk).
                    // (Someone nearby asks us because we are here: that says nothing about the copy.)
                    if (req.onRelay && !toNearby) reverifyBackupAfterDirectAsk(ref)
                    streamServe(ref, requester, resume, toNearby)
                }
                is HeavyWorkPolicy.ServeDecision.HintRelay -> {
                    if (cid == null || !noteRelayHint(ref, requester)) return@launch
                    Log.i("MediaSync", "media REQ ${ref.take(12)} from=${requester.take(8)} — on a relay: hinting instead of streaming")
                    reverifyBackupAfterDirectAsk(ref)
                    CallManager.sealedSend(Wire.MEDIA_AVAILABLE, mediaFrameBody(ref, cid, ""), requester)
                    QaStats.bump("relay_hints_sent")
                }
                is HeavyWorkPolicy.ServeDecision.HintWhenUploaded -> {
                    if (!noteRelayHint(ref, requester)) return@launch
                    Log.i("MediaSync", "media REQ ${ref.take(12)} from=${requester.take(8)} — our relay upload is pending: finishing it first")
                    synchronized(hintOnUpload) {
                        hintOnUpload.getOrPut(ref) { HashMap() }[requester] = cid.orEmpty()
                        if (hintOnUpload.size > 500) hintOnUpload.clear()
                    }
                    promoteBackup(ref)
                    QaStats.bump("relay_hints_deferred")
                }
                is HeavyWorkPolicy.ServeDecision.Decline -> {
                    QaStats.declined(verdict.why)
                    Log.i("MediaSync", "media REQ ${ref.take(12)} from=${requester.take(8)} — not serving: ${verdict.why}")
                }
            }
        }
    }

    /** A backup of [ref] just landed on a relay: answer everyone told to wait for it (frame 32). */
    private fun mediaBackupLanded(ref: String, circleId: String) {
        val waiting = synchronized(hintOnUpload) { hintOnUpload.remove(ref) } ?: return
        val me = runCatching { social.myNodeHex() }.getOrNull()
        for ((requester, cid) in waiting) {
            if (requester == me) continue   // own devices re-ask on their own lane
            Log.i("MediaSync", "media ${ref.take(12)} landed on a relay — telling ${requester.take(8)}")
            CallManager.sealedSend(Wire.MEDIA_AVAILABLE, mediaFrameBody(ref, cid.ifEmpty { circleId }, ""), requester)
            QaStats.bump("relay_hints_sent")
        }
    }

    /** Open [ref] as a plaintext file and stream it (all of it, or a resume's missing chunks). */
    private fun streamServe(ref: String, requester: String, resume: MediaResume.Request?, toNearby: Boolean) {
        // Rate-limit: a waiting requester re-asks every cycle, so without this we re-served the same
        // blobs hundreds of times and flooded the send queue so nothing drained. One serve per ref per
        // 25s (a resume skips it — it only asks for holes, and a stamped first serve must not block it).
        if (resume == null && !shouldServeNearby(ref)) return
        serveOnce(ref, requester) {
            val sf = LocalMedia.openForServing(ref) ?: return@serveOnce
            try {
                val size = sf.file.length()
                val total = maxOf(1, ((size + mediaChunkSize - 1) / mediaChunkSize).toInt())
                // A declared total that disagrees with ours means their partial was built against
                // different bytes, so their bitmap indexes something else and honouring it would leave
                // permanent holes: send everything and let the content-address check at adopt decide.
                // Expanding their bitmap only HERE — after the totals agree — is what bounds the work by
                // a file we hold rather than by the chunk count the peer declared.
                val missing = if (resume != null && total == resume.total) {
                    val theirs = MediaResume.indices(resume.bitmap, total)
                    (0 until total).filterNot { it in theirs }.toSet()
                } else null
                if (missing != null && missing.isEmpty()) return@serveOnce   // last chunk in flight
                if (resume != null) Log.i("MediaSync", "resume ref=${ref.take(12)} from=${requester.take(8)}: ${missing?.size ?: total}/$total chunks still needed")
                sendMediaChunks(ref, sf.file, requester, missing, toNearby)
            } finally {
                sf.release()
            }
        }
    }

    /** The heavy-I/O gate lifted (call over, cooled down, Battery Saver off): resume parked work. */
    private fun heavyWorkLifted() {
        if (!ready) return
        Log.i(TAG, "heavy-work gate lifted — resuming media prefetch + relay uploads")
        runCatching { requestMissingMedia() }
        runCatching { drainPersistedBackups() }
    }

    /**
     * Serves currently streaming, keyed `ref|requester`.
     *
     * A serve is slow by construction, so the requester re-asks while it waits — and without this that
     * second request happily started ANOTHER full serve of the same file. Three or four pile up,
     * compete for the same link, and none of them finishes, so the media never arrives and the
     * requester asks again. Forever. (iOS hit exactly this: one video re-requested 16 times in 20
     * minutes; fixed there in c67226c.) During a transfer, doing nothing IS the correct response —
     * the bytes are already on their way, and if they stop, the resume request picks up the holes.
     */
    private val servingNow = HashSet<String>()

    /** Run [body] as the one serve for this (ref, requester), or drop it if one is already running. */
    private fun serveOnce(ref: String, requesterHex: String, body: suspend () -> Unit) {
        val key = "$ref|$requesterHex"
        synchronized(servingNow) {
            if (!servingNow.add(key)) {
                Log.i("MediaSync", "serve ref=${ref.take(12)} — already streaming to ${requesterHex.take(8)}, ignoring")
                return
            }
        }
        scope.launch {
            try { body() } finally { synchronized(servingNow) { servingNow.remove(key) } }
        }
    }

    /**
     * Stream [bytes] to [requesterHex] as individually-sealed 32KB chunks. OWN-device requests (the
     * requester is my own account) are symmetric-sealed with the account-derived key so they ALWAYS open
     * on a sibling (KEM-to-self decap is unreliable); a friend requester gets a per-recipient KEM seal.
     * Runs on the IO scope — file read + seal happen off the main thread (heavy streaming caused severe
     * UI lag on iOS when on-main). iOS sendMediaChunks parity.
     *
     * [missing] (from a resume request, frame 33) restricts the stream to the chunks the requester
     * says it still needs. Skipping costs nothing — no copy, no seal, no send — so a transfer that
     * died on its last chunk costs one chunk to finish rather than the whole file again. Null sends
     * everything, which is what a first request (frame 3) always means.
     *
     * [toNearby] sends over the local link ALONE: sending each piece over the internet too, and
     * waiting for that copy, made the nearby one crawl. True when every wanted chunk went.
     */
    private suspend fun sendMediaChunks(
        ref: String, file: java.io.File, requesterHex: String, missing: Set<Int>?, toNearby: Boolean,
    ): Boolean {
        // Read from the FILE, one chunk at a time (Apple parity): the whole plaintext used to sit on
        // the managed heap for the entire serve, plus a copy per chunk.
        val size = file.length()
        val total = maxOf(1, ((size + mediaChunkSize - 1) / mediaChunkSize).toInt())
        SyncMetrics.incOut()   // a media item is being served/pushed (iOS nbMediaOut += 1)
        val refBytes = ref.toByteArray(Charsets.UTF_8)
        val isOwn = runCatching { social.myNodeHex() }.getOrNull() == requesterHex
        QaStats.bump(if (isOwn) "served_direct_own" else "served_direct_friend")
        if (isOwn) HistoryHandoff.shared?.noteSending(ref)   // a hand-off's direct media counts up
        val buf = ByteArray(mediaChunkSize)
        java.io.RandomAccessFile(file, "r").use { raf ->
            for (index in 0 until total) {
                if (missing != null && index !in missing) continue   // requester already has it
                // A call started / Battery Saver / hot mid-stream: stop here. The requester holds a
                // partial and resumes (frame 33) from this exact chunk once the gate lifts. Friends
                // stop earlier (the friend-serving line); own devices only on a full suspend.
                val cond = if (index % 64 == 0) HeavyWorkMonitor.refresh() else HeavyWorkMonitor.current
                val allowed = if (isOwn || toNearby) cond.nearbyServingAllowed else cond.peerServingAllowedForFriends
                if (!allowed) {
                    Log.i("MediaSync", "serve ref=${ref.take(12)} → ${requesterHex.take(8)}: paused at chunk $index/$total — ${cond.reason}")
                    return false
                }
                val offset = index.toLong() * mediaChunkSize
                val len = minOf(mediaChunkSize.toLong(), size - offset).toInt()
                if (len <= 0) break
                raf.seek(offset)
                raf.readFully(buf, 0, len)
                val chunk = buf.copyOf(len)
                val sealed = if (isOwn) sealOwnMedia(chunk) else runCatching { social.sealMedia(requesterHex, chunk) }.getOrNull()
                if (sealed == null) {
                    // A failed seal abandons the transfer MID-FILE, leaving the requester with a partial
                    // set it can't complete on its own — say which chunk rather than stopping silently.
                    // (With resume that partial is no longer a dead end: it re-asks for exactly the holes.)
                    Log.w("MediaSync", "serve ref=${ref.take(12)} → ${requesterHex.take(8)}: seal FAILED at chunk $index; transfer abandoned")
                    return false
                }
                if (toNearby) {
                    if (!nearbyLink.sendTo(requesterHex, Wire.frame(Wire.MEDIA_CHUNK, chunkFrame(refBytes, index, total, sealed)))) {
                        Log.i("MediaSync", "serve ref=${ref.take(12)} → ${requesterHex.take(8)}: nearby link lost at chunk $index/$total")
                        return false
                    }
                } else {
                    sendFrameAwait(Wire.MEDIA_CHUNK, chunkFrame(refBytes, index, total, sealed), requesterHex)
                }
                if (!isOwn) QaStats.bump("served_direct_friend_bytes", len.toLong())
            }
        }
        return true
    }

    private fun chunkFrame(refBytes: ByteArray, index: Int, total: Int, sealed: ByteArray): ByteArray =
        ChunkFrame.encode(refBytes, index, total, sealed)

    /** Frame 5: reassemble sealed chunks; store the media when complete. */
    private fun handleMediaChunk(body: ByteArray) {
        val frame = ChunkFrame.decode(body) ?: return
        val ref = frame.ref; val index = frame.index; val total = frame.total; val sealed = frame.sealed
        // Bound every peer-controlled field before it indexes a file offset or sizes an allocation.
        if (!MediaRefSafety.isSafe(ref) || total <= 0 || total > MediaResume.MAX_CHUNKS) return
        if (index < 0 || index >= total) return
        if (LocalMedia.has(ref)) return
        // Own-device chunks are symmetric (account-key) sealed; friend chunks are KEM. Try the cheap
        // symmetric open first, then fall back to the engine's KEM open. iOS handleMediaChunk parity.
        val plain = openOwnMedia(sealed) ?: runCatching { social.openMedia(sealed) }.getOrNull() ?: return
        // An over-long chunk would spill past its slot and corrupt the NEXT chunk's bytes, which the
        // content-address check would then blame on the whole transfer. Refuse it instead.
        if (plain.isEmpty() || plain.size > mediaChunkSize) return
        val entry = synchronized(incomingLock) {
            val existing = incomingMedia[ref]
            if (existing != null && existing.total == total) existing else {
                // A total that disagrees with the one we're reassembling against means the sender is
                // serving different bytes — the old partial's indices point at a different file, so
                // start clean rather than interleaving two files into one.
                existing?.let { runCatching { it.part.delete() } }
                val fresh = IncomingMedia(LocalMedia.newPlainPart(ref) ?: return, total)
                incomingMedia[ref] = fresh
                // Registered the moment it starts, so even a transfer interrupted seconds in has a
                // durable home to resume into (and the orphan sweep knows to spare its part file).
                ReassemblyStore.note(ref, fresh.part.name, total, MediaResume.bitmap(emptySet(), total), force = true)
                fresh
            }
        }
        // Bytes FIRST, bookkeeping second — and never the other way round. Persisted progress may lag
        // the file (ReassemblyStore debounces), and that is only safe in one direction: understating
        // what we hold costs one re-sent chunk, while recording a chunk we never wrote would leave a
        // hole nothing ever asks for again.
        if (!LocalMedia.writePartAt(entry.part, index.toLong() * mediaChunkSize, plain)) return
        val complete = synchronized(incomingLock) {
            entry.got.add(index)
            if (entry.got.size < entry.total) {
                ReassemblyStore.note(ref, entry.part.name, entry.total, MediaResume.bitmap(entry.got, entry.total))
                false
            } else {
                incomingMedia.remove(ref)   // detach first so a failure below can't leak the entry
                true
            }
        }
        if (!complete) {
            // Direct chunks drive the same i/n as a relay restore — coalesced to ~10 Hz, since every
            // publish is a Main hop — and keep the spinner up exactly while they keep coming.
            val now = System.currentTimeMillis()
            val last = chunkProgressAt[ref] ?: 0L
            if (now - last >= 100) {
                chunkProgressAt[ref] = now
                val got = synchronized(incomingLock) { entry.got.size }
                noteRestoreProgress(ref, got, total)
            }
            return
        }
        chunkProgressAt.remove(ref)
        // Whether the adopt succeeds or rejects the bytes on a digest mismatch, this reassembly is
        // over: on rejection the part file is already gone, so leaving the record behind would
        // resurrect a bitmap whose bytes no longer exist and stall the ref forever.
        val ok = LocalMedia.adoptPlainPart(DEFAULT_CIRCLE, ref, entry.part)
        ReassemblyStore.clear(ref)
        if (!ok) { clearRestoreProgress(ref); return }
        mediaArrived(ref)   // clears the spinner/i-of-n and counts it received (once per ref)
        QaStats.bump("received_via_direct")
        scope.launch(Dispatchers.Main) { feedVersion.value++ }
        // "Save others' posts to Photos" — per-circle override (received media stores under the
        // default circle), falling back to the app-wide default.
        if (CircleSettings.saveOthers(DEFAULT_CIRCLE)) scope.launch { MediaSaver.autoSave(appContext, ref) }
    }

    /**
     * Frame 33 — a RESUME request: serve only the chunks the requester says it is still missing.
     *
     * Skipping is free (no copy, no seal, no send), so finishing a transfer that died on its last
     * chunk costs one chunk instead of the whole file again. Frame 3 is untouched and still means
     * "send everything", which is what a first request always means and what every un-upgraded peer
     * in the field will keep sending.
     */
    private fun handleMediaResumeRequest(body: ByteArray, viaNearby: Boolean) {
        val req = MediaResume.decode(body) ?: return
        if (!MediaRefSafety.isSafe(req.ref) || !LocalMedia.has(req.ref)) return
        // Same relay-first / heavy-I/O / link gates as a first request; the bitmap is honoured in
        // streamServe.
        relayFirstServe(req.ref, req.requesterHex, resume = req, viaNearby = viaNearby)
    }

    /**
     * Ask for [ref]: frame 33 with our bitmap when we hold a partial, else the plain frame 3.
     *
     * An un-upgraded peer drops frame 33 on the floor and says nothing, so silence is the only signal
     * we get — hence the timed fallback to a full request. ONE bounded coroutine per ref (see
     * [resumeFallbackPending]); a peer re-requesting cannot pile these up.
     */
    private fun askForMedia(ref: String, plainPayload: ByteArray, targets: List<String>) {
        val myHex = nodeIdHex
        val resume = synchronized(incomingLock) {
            val e = incomingMedia[ref]
            if (e == null || e.got.isEmpty() || e.total <= 0) null
            else MediaResume.encode(myHex, ref, e.total, e.got)
        }
        // MY OWN DEVICES GET THE ASK TOO. [targets] is the contact list, and my own devices are not
        // contacts — they live in the account's device roster. Without this a phone and a desktop on
        // the same account could each be holding what the other needs, both online, with no lane
        // between them: the fetch just kept "asking peers" that could never answer. (Apple parity:
        // `FeedStore.askForMedia`.)
        if (resume == null) {
            sendMediaAsk(Wire.MEDIA_REQ, plainPayload, targets)
            return
        }
        sendMediaAsk(Wire.MEDIA_RESUME_REQ, resume, targets)
        val before = synchronized(incomingLock) {
            if (!resumeFallbackPending.add(ref)) return
            incomingMedia[ref]?.got?.size ?: 0
        }
        scope.launch {
            kotlinx.coroutines.delay(8_000)
            synchronized(incomingLock) { resumeFallbackPending.remove(ref) }
            if (LocalMedia.has(ref)) return@launch
            if (synchronized(incomingLock) { incomingMedia[ref]?.got?.size ?: 0 } != before) return@launch
            Log.i("MediaSync", "resume ref=${ref.take(12)}: no answer to frame 33 — falling back to a full request")
            sendMediaAsk(Wire.MEDIA_REQ, plainPayload, targets)
        }
    }

    /** One ask to [targets] and my own devices, over the nearby link first to whoever is on it. The
     *  internet copy is fire-and-forget (and covers their other devices): nothing waits on it, and a
     *  holder that is nearby answers over nearby whichever copy reaches it. */
    private fun sendMediaAsk(type: Int, payload: ByteArray, targets: List<String>) {
        val frame = Wire.frame(type, payload)
        sendNearbyAsync(accountHexOrNull(), frame)
        for (idHex in targets) {
            if (isNearbyFriend(idHex)) sendNearbyAsync(idHex, frame)
            sendFrame(type, payload, idHex)
        }
        liveDeliverToMyDevices(type, payload)
    }

    /** Pick half-finished transfers back up at launch instead of restarting them from chunk 0.
     *  Must run BEFORE anything can sweep scratch, or the 99%-complete file is deleted as an orphan. */
    private fun restoreReassemblies() {
        for (r in runCatching { ReassemblyStore.restore() }.getOrDefault(emptyList())) {
            val part = LocalMedia.partFile(r.part)
            if (part == null || !MediaRefSafety.isSafe(r.ref)) { ReassemblyStore.clear(r.ref); continue }
            // Adopted while we were away (relay restore, a sibling device) — drop the scratch.
            if (LocalMedia.has(r.ref)) {
                runCatching { part.delete() }
                ReassemblyStore.clear(r.ref)
                continue
            }
            val got = MediaResume.indices(r.got, r.total)
            synchronized(incomingLock) {
                incomingMedia[r.ref] = IncomingMedia(part, r.total).also { it.got.addAll(got) }
            }
            Log.i("MediaSync", "resume restored ref=${r.ref.take(12)}: ${got.size}/${r.total} chunks already on disk")
        }
    }

    /**
     * Send a frame and WAIT for it, instead of firing a coroutine that outlives the caller.
     *
     * [sendFrame] launches per call, which is right for one-off frames and very wrong for a serve
     * loop: a 200 MB video is ~6,400 chunks, each launching a coroutine holding its own 32 KB frame
     * copy, for every device on the roster. Nothing awaited them, so the loop ran to completion in
     * milliseconds and left tens of thousands of queued sends holding the entire file in memory —
     * an unbounded backlog that gets worse the slower the link is.
     *
     * Awaiting each send makes the serve loop self-pacing: it cannot outrun the transport, memory
     * stays at one chunk, and the rate matches the actual link rather than a fixed sleep (which would
     * be both slower than necessary on a fast link and still unbounded on a slow one).
     */
    private suspend fun sendFrameAwait(type: Int, payload: ByteArray, toNodeHex: String) {
        val n = node ?: return
        val frame = Wire.frame(type, payload)
        val targets = dialTargetsFor(toNodeHex)
        coroutineScope { targets.map { t -> async { runCatching { n.sendToNode(t, frame) } } }.awaitAll() }
    }

    /** Transport dial set for one account (or device) id, best-first — see [DialOrder]. */
    private fun dialTargetsFor(toNodeHex: String): List<String> {
        val resolved = runCatching { social.deviceNodeIdsFor(toNodeHex) }
            .getOrNull()?.takeIf { it.isNotEmpty() } ?: listOf(toNodeHex)
        return DialOrder.targets(toNodeHex, resolved, deviceHintsFor(toNodeHex))
    }

    private fun sendFrame(type: Int, payload: ByteArray, toNodeHex: String) {
        val n = node ?: return
        val frame = Wire.frame(type, payload)
        scope.launch {
            // Transport edge (parity with iOS sendIroh): callers address an ACCOUNT id so the
            // social/allow logic stays on account ids; expand to that account's authorized DEVICE
            // ids here — under device-seed transport the account id alone resolves to NO node, so
            // an unexpanded send (calls' accept/ICE, media requests) silently reaches nobody.
            // deviceNodeIdsFor is identity for an unknown/device-id input, so pre-expanded callers
            // (dialTargets) stay correct.
            // Invite-link dial hints bridge the roster bootstrap: until this contact's signed
            // roster lands, their account id resolves to no node — the hint is the only real id,
            // so it goes FIRST and the dead account id is dropped ([DialOrder]).
            val targets = dialTargetsFor(toNodeHex)
            // Every target CONCURRENTLY: serially, a dead account id's ~30s connect timeout (and its
            // dial-gate strike) ran before the device id that actually answers was even tried.
            val results = coroutineScope {
                targets.map { t -> async { runCatching { n.sendToNode(t, frame) } } }.awaitAll()
            }
            if (results.none { it.isSuccess }) {
                val lastErr = results.lastOrNull { it.isFailure }?.exceptionOrNull()?.message
                Log.d(TAG, "send type=$type to ${toNodeHex.take(8)} failed: $lastErr")
            }
        }
    }

    // ---- Persistence ---------------------------------------------------------------------

    /** Save-before-send for key material authored OUTSIDE a post (iOS `durableKeyState` parity):
     *  building a bundle / head / backfill can rotate an epoch or author a key commit, a genesis, an
     *  Add/Remove/Update commit or a (re-)Welcome — minted with fresh randomness. Called after
     *  producing envelopes and BEFORE sending them, so a kill after the send can never relaunch on
     *  state that minted different ones (the fork the e2e `launch` kill exposed). */
    private fun durableKeyState() {
        if (runCatching { social.keyStateUnsaved() }.getOrDefault(false)) persist()
    }

    /** False when it did not reach the disk: what is only true once it is saved (a post counted as fetched) must wait. */
    private fun persist(): Boolean {
        val startedAtMs = System.currentTimeMillis()
        return runCatching { stateStore.save { social.exportState() } }
            .onSuccess { QaPerf.notePersistExport(startedAtMs) }   // the QA dump's perf.persistExportCount
            .onFailure { Log.e(TAG, "persist failed", it) }
            .isSuccess
    }

    /** This launch found the history missing: the engine's circles are what the boot made, not what the account has. */
    @Volatile internal var startedEmpty = false
        private set
    private const val HISTORY_MISSING = "historyMissingSince"
    /** Posts may be missing on this device, so "no post names it" says nothing about a media file (Apple `MediaSweepGuard`). */
    internal fun historyMissing(): Boolean = gcPrefs.getLong(HISTORY_MISSING, 0L) > 0L

    /** What this device remembers having fetched speaks of posts that are gone, and no poll would ask for them
     *  again: forget it. And nothing unasked deletes media until the person cleans up. */
    private fun historyWentMissing() {
        Log.e(TAG, "this device's history is missing: reading the relays again, unasked media cleanup is on hold")
        startedEmpty = true
        gcPrefs.edit().putLong(HISTORY_MISSING, System.currentTimeMillis()).commit()
        seenMailbox.clear()
        runCatching { seenMailboxFile.delete() }
        RelayHistoryResync.resetJournal()
        invalidateListDigests()
    }

    // ---- the 7-day copy (HistoryCopies) -----------------------------------------------------

    private fun mergeHistoryCopies(): Boolean {
        val store = stateStore
        return store.copies.list().count { c ->
            store.openCopy(c)?.let { plain -> runCatching { social.importEarlierCopy(plain).usable }.getOrDefault(false) } == true
        } > 0
    }

    /** When this device's history last got suddenly smaller (ms), if what it was before is still kept. Blocking. */
    fun historyCopyKeptAt(): Long? =
        if (!ready) null else runCatching { stateStore.copies.list().maxOfOrNull { it.keptAt * 1000 } }.getOrNull()

    fun eraseHistoryCopy() { runCatching { stateStore.copies.erase() } }

    /** Bring back what the copies hold and this device doesn't. Only adds. Blocking. False: none of them could be
     *  used, or the result could not be saved (the copies stay). */
    fun restoreHistoryCopy(): Boolean {
        if (!ready) return false
        val had = runCatching { social.circles().map { it.id }.toSet() }.getOrNull() ?: return false
        if (!mergeHistoryCopies()) return false
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            if (c.id in had) continue
            // A conversation deleted by hand stays deleted (its watermark says so). Anything else that returns was
            // asked for just now, which is newer than whatever removed it: without this the next sync takes it away.
            if (dmClearedBefore(c.id) != null && CircleDeletion.isDeleted(c.id)) runCatching { social.leaveCircle(c.id) }
            else CircleDeletion.markRecreated(c.id)
        }
        // People who were blocked or removed stay out.
        blocked.toList().forEach { runCatching { social.blockMember(it) } }
        CircleRemovals.all().forEach { runCatching { social.removeFromCircle(it.substringBefore('|'), it.substringAfter('|')) } }
        val saved = persist()
        if (saved) eraseHistoryCopy()
        bumpCircles()
        scope.launch(Dispatchers.Main) { feedVersion.value++ }
        selfSyncNudge()
        return saved
    }

    private fun restoreState() {
        runCatching { stateStore.copies.expire() }
        // Migrate the old shared (un-keyed) state into THIS identity's keyed file once, then delete
        // the shared file so no future identity can pick it up.
        val store = stateStore
        if (!stateFile.exists() && !sealedStateFile.exists() && legacyStateFile.exists()) {
            val usable = runCatching { social.importStateChecked(legacyStateFile.readBytes()).usable }.getOrDefault(false)
            if (!usable) {
                // Not deleted and not saved over: it may be all there is.
                runCatching { legacyStateFile.renameTo(File(legacyStateFile.path + ".unreadable-" + System.currentTimeMillis())) }
                historyWentMissing()
                return
            }
            runCatching { store.save { social.exportState() } }
                .onSuccess { runCatching { legacyStateFile.delete() } }
            return
        }
        when (val loaded = store.load()) {
            is SealedStateFile.Load.Loaded -> {
                // The engine says whether it could use them. It used to say nothing, and the next save put the
                // empty engine in the file's place.
                val imported = runCatching { check(social.importStateChecked(loaded.bytes).usable) { "unusable" } }
                    .onFailure { Log.e(TAG, "restore failed", it) }
                if (imported.isFailure) {
                    store.setAsideLoaded()
                    historyWentMissing()
                    return
                }
                // First launch on a sealing build: write the sealed copy now (verified, then the plaintext
                // goes) instead of waiting for the next change to persist.
                if (imported.isSuccess && loaded.fromLegacy) {
                    runCatching { store.save { social.exportState() } }
                        .onFailure { Log.w(TAG, "state sealing deferred; plaintext kept") }
                }
            }
            SealedStateFile.Load.Unreadable ->
                // Never overwrite: every later persist is refused for this process (see SealedStateFile).
                Log.e(TAG, "sealed state could not be opened; leaving it untouched")
            is SealedStateFile.Load.Missing -> {
                loaded.earlier?.let { runCatching { social.importEarlierCopy(it) } }
                mergeHistoryCopies()
                historyWentMissing()
            }
            // No state, and yet a record of what was fetched into it.
            SealedStateFile.Load.Absent -> if (seenMailboxFile.length() > 0) historyWentMissing()
        }
    }

    private fun loadContacts() {
        val raw = prefs.getString("contacts", null) ?: return
        runCatching {
            val arr = JSONArray(raw)
            contacts.clear()
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                contacts.add(Contact(o.getString("id"), o.getString("name"), o.optString("v", "")))
            }
        }
    }

    private fun saveContacts() {
        val arr = JSONArray()
        contacts.forEach { arr.put(JSONObject().put("id", it.idHex).put("name", it.name).put("v", it.verifyHex)) }
        prefs.edit().putString("contacts", arr.toString()).apply()
    }

    private fun loadBlocked() {
        val raw = prefs.getString("blocked", null) ?: return
        runCatching {
            val arr = JSONArray(raw)
            blocked.clear()
            for (i in 0 until arr.length()) blocked.add(arr.getString(i))
        }
    }

    private fun saveBlocked() {
        val arr = JSONArray()
        blocked.forEach { arr.put(it) }
        prefs.edit().putString("blocked", arr.toString()).apply()
    }

    /**
     * Load the redundant relay set. New format is `relays` (circleId -> JSON array of node hexes).
     * The legacy `relayNodes` (circleId -> single node hex string) is migrated in idempotently:
     * each legacy entry is appended to the list if not already present. The migration re-runs
     * harmlessly on every load until the next [saveRelayNodes] clears the legacy key.
     */
    private fun loadRelayNodes() {
        relayNodes.clear()
        suppressedRelays.clear()
        forgotAtRelays.clear()
        clearedRelayForgets.clear()
        relayEntries.clear()
        defaultRelayHex = prefs.getString("relayDefault", "") ?: ""
        prefs.getString("relaysSuppressed", null)?.let { raw ->
            runCatching { val a = JSONArray(raw); for (i in 0 until a.length()) suppressedRelays.add(a.getString(i)) }
        }
        prefs.getString("relaysForgotAt", null)?.let { raw ->
            runCatching { val o = JSONObject(raw); o.keys().forEach { k -> forgotAtRelays[k] = o.getLong(k) } }
        }
        prefs.getString("relaysClearedForgot", null)?.let { raw ->
            runCatching { val o = JSONObject(raw); o.keys().forEach { k -> clearedRelayForgets[k] = o.getLong(k) } }
        }
        // MIGRATION: relays deleted BEFORE the deletion-timestamp existed are in `suppressed` but have no
        // `forgotAt`. Without a deletion time the LWW gate can't tell a real re-add from a mere reopen, so
        // those old deletions leaked back. Stamp them "deleted now" so a re-announce carrying the relay's
        // ORIGINAL (older) adoption time loses. Mirrors iOS. */
        run {
            var migrated = false
            val nowStamp = relayNow()
            for (hex in suppressedRelays) if (forgotAtRelays[hex] == null) { forgotAtRelays[hex] = nowStamp; migrated = true }
            if (migrated) saveRelayNodes()
        }
        // New multi-relay format.
        prefs.getString("relays", null)?.let { raw ->
            runCatching {
                val o = JSONObject(raw)
                o.keys().forEach { cid ->
                    val arr = o.getJSONArray(cid)
                    val list = mutableListOf<String>()
                    for (i in 0 until arr.length()) {
                        val hex = arr.getString(i)
                        if (hex.isNotEmpty() && !list.contains(hex)) list.add(hex)
                    }
                    if (list.isNotEmpty()) relayNodes[cid] = RelayNodeMap.newList(list)
                }
            }
        }
        // Idempotent migration of the legacy single-relay-per-circle map.
        prefs.getString("relayNodes", null)?.let { raw ->
            runCatching {
                val o = JSONObject(raw)
                o.keys().forEach { cid ->
                    val hex = o.getString(cid)
                    if (hex.isNotEmpty()) {
                        val list = relayNodes.getOrPut(cid) { RelayNodeMap.newList() }
                        if (!list.contains(hex)) list.add(hex)
                    }
                }
            }
        }
        // Load persisted per-relay RelayEntry records (deactivate-not-erase metadata).
        SecretPrefs.migrate(prefs, "contacts", "relayEntries")
        SecretPrefs.migrate(prefs, "contacts", "relaysErased")
        SecretPrefs.get(prefs, "contacts", "relayEntries")?.let { raw ->
            runCatching {
                val a = JSONArray(raw)
                for (i in 0 until a.length()) {
                    val e = RelayEntryCodec.decode(a.getJSONObject(i), relayNow())
                    relayEntries[e.hex] = e
                }
            }
        }
        SecretPrefs.get(prefs, "contacts", "relaysErased")?.let { raw ->
            runCatching {
                val a = JSONArray(raw)
                for (i in 0 until a.length()) {
                    val o = a.getJSONObject(i)
                    val hex = o.getString("hex")
                    erasedRelays[hex] = ErasedRelay(
                        entry = RelayEntry(
                            hex = hex,
                            name = o.optString("name", shortRelayName(hex)),
                            active = false,
                            lastSeenMs = o.optLong("erasedAt", relayNow()),
                            isS3 = o.optBoolean("isS3", hex.startsWith("s3:")),
                            httpUrls = o.optJSONArray("httpUrls")?.let { arr ->
                                (0 until arr.length()).mapNotNull { j -> arr.optString(j).takeIf { it.isNotEmpty() } }
                            } ?: emptyList(),
                            httpToken = o.optString("httpToken", ""),
                            derpUrl = o.optString("derpUrl", ""),
                        ),
                        circles = o.optJSONArray("circles")?.let { arr ->
                            (0 until arr.length()).mapNotNull { j -> arr.optString(j).takeIf { it.isNotEmpty() } }
                        } ?: emptyList(),
                        wasDefault = o.optBoolean("wasDefault", false),
                        erasedAt = o.optLong("erasedAt", relayNow()),
                    )
                }
                pruneErasedRelays()
            }
        }
        // Migrate any relay that only exists in relayNodes/the default into a RelayEntry.
        migrateRelayEntries()
        upgradeRelayUrlsToHttps()
        refreshHavenFabric()
        noteRelayJoins()   // seeds the join snapshot: what we load was introduced in an earlier run
    }

    /**
     * Push live DERP URLs into SharedPreferences for [CallManager] ICE **and** into the Rust
     * process policy via [uniffi.haven_ffi.applyDerpUrls]. Also persists circle TURN for WebRTC.
     * When a messaging node is already live on a different map, schedules a debounced soft rebind.
     */
    private fun refreshHavenFabric() {
        if (!this::appContext.isInitialized) return
        val urls = activeFabricUrls()
        val turnUrls = linkedSetOf<String>()
        var turnUser = ""
        var turnPass = ""
        for (e in relayEntries.values) {
            if (!e.active || e.turnUrls.isEmpty()) continue
            turnUrls.addAll(e.turnUrls)
            if (turnUser.isEmpty() && e.turnUser.isNotEmpty() && e.turnPass.isNotEmpty() &&
                TurnCredentialPolicy.mayUse(e.turnUser, TurnCredentialPolicy.nowSecs())) {
                turnUser = e.turnUser
                turnPass = e.turnPass
            }
        }
        val fabricPrefs = appContext.getSharedPreferences("haven.fabric", android.content.Context.MODE_PRIVATE)
        fabricPrefs.edit()
            .putStringSet("derpUrls", urls.toSet())
            .putStringSet("turnUrls", turnUrls)
            .putString("turnUser", turnUser)
            .apply()
        SecretPrefs.put(fabricPrefs, "fabric", "turnPass", turnPass)
        // Sorted list for stable policy; empty → n0 only.
        runCatching { uniffi.haven_ffi.applyDerpUrls(urls) }
        scheduleFabricRebindIfNeeded(urls)
    }

    /**
     * DERP bases we have WATCHED fail. Excluded from the fabric until the cool-down expires.
     *
     * A custom DERP that is merely *configured* was treated as a working one, and that is how a
     * single stale hostname took the whole device offline: a free-tunnel URL rotates, iroh stays
     * pinned to the dead one, peers never rendezvous, and everything downstream of p2p — contact
     * announces (which carry the NEW hostname), DMs, media — stops. Every recovery path needed the
     * fabric that the dead URL had just broken, so nothing could climb out.
     *
     * Dropping a dead base is safe in the direction that matters: [refreshHavenFabric] falls back
     * to n0 when the list is empty, so the worst case of a false positive is public rendezvous
     * instead of the NAS's — which is exactly how the device re-learns the new hostname and gets
     * its own fabric back.
     */
    private val derpDeadUntilMs = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val DERP_DEAD_MS = 300_000L

    /** The front door answered — it is a relay, not a rotated hostname. */
    fun noteFabricBaseAlive(url: String) { derpDeadUntilMs.remove(url.trimEnd('/')) }

    /** The front door did not answer as a relay. Stand it down so the fabric can fall back to n0. */
    private fun noteFabricBaseDead(url: String) {
        val u = url.trimEnd('/')
        if (u.isEmpty()) return
        val prev = derpDeadUntilMs.put(u, System.currentTimeMillis() + DERP_DEAD_MS)
        if (prev == null || prev < System.currentTimeMillis()) {
            Log.i(TAG, "fabric base $u looks gone — falling back to n0 rendezvous so peers can " +
                "reach us again (and so an announce can teach us the current hostname)")
            refreshHavenFabric()
        }
    }

    private fun fabricBaseAlive(url: String): Boolean {
        val u = url.trimEnd('/')
        if ((derpDeadUntilMs[u] ?: 0L) > System.currentTimeMillis()) return false
        // Reuse what the HTTP layer already learned. DERP and the front door are the SAME hostname,
        // so a base sitting in the http bad-window is a base we have just failed to reach — and
        // that is precisely when rendezvous must not stay pinned to it. Without this the evidence
        // existed and went unused: once the URL was marked bad, `httpUrlsFor` returned empty, the
        // HTTP branch stopped running altogether, and nothing was left to notice the host was gone.
        val bad = httpUrlBad[u] ?: httpUrlBad[url] ?: 0L
        return bad <= System.currentTimeMillis()
    }

    private fun activeFabricUrls(): List<String> =
        relayEntries.values
            .filter { it.active && it.derpUrl.isNotEmpty() && fabricBaseAlive(it.derpUrl) }
            .map { it.derpUrl }
            .toSortedSet()
            .toList()

    private fun scheduleFabricRebindIfNeeded(urls: List<String>) {
        if (node == null || urls.isEmpty() || urls == fabricBoundUrls || fabricRebindInFlight) return
        val gen = synchronized(this) { fabricRebindGen += 1; fabricRebindGen }
        Log.i(TAG, "fabric rebind scheduled (urls=${urls.size})")
        scope.launch {
            delay(2_000)
            if (gen != fabricRebindGen) return@launch
            rebindTransportForFabric()
        }
    }

    /**
     * Stop the messaging node fully, re-apply fabric, start again, re-attach relay host if needed.
     * Must not dual-bind the same device seed (iroh same-key scar).
     */
    private suspend fun rebindTransportForFabric() {
        if (fabricRebindInFlight) return
        val target = activeFabricUrls()
        if (target.isEmpty() || target == fabricBoundUrls) return
        fabricRebindInFlight = true
        try {
            Log.i(TAG, "fabric rebind starting…")
            val wasHosting = relayHost != null
            if (wasHosting) {
                runCatching { relayHost?.disable() }
                relayHost = null
                withContext(Dispatchers.Main) { hosting.value = false }
            }
            val old = node
            node = null
            withContext(Dispatchers.Main) { started.value = false; internetActive.value = false }
            if (old != null) {
                runCatching { old.shutdown() }
                delay(250)
            }
            runCatching { uniffi.haven_ffi.applyDerpUrls(activeFabricUrls()) }
            node = HavenNode.start(DeviceKeyStore.deviceAccount().secretSeed(), this@HavenNet)
            fabricBoundUrls = activeFabricUrls()
            withContext(Dispatchers.Main) { started.value = true; internetActive.value = true }
            Log.i(TAG, "fabric rebind ok urls=${fabricBoundUrls.size}")
            publishAccountDevices()   // the record is per-endpoint - re-publish on the new node
            if (wasHosting) {
                // Light re-attach (same as startHosting but without re-adopt storm).
                val n = node
                if (n != null) {
                    val dir = File(appContext.filesDir, "relay").apply { mkdirs() }.absolutePath
                    val h = runCatching {
                        uniffi.haven_ffi.RelayServerHandle.attachWithLimits(
                            n, dir,
                            relayMediaMaxAgeDays.toUInt(),
                            relayMediaMaxBytes.toULong(),
                        )
                    }.getOrNull()
                    if (h != null) {
                        relayHost = h
                        withContext(Dispatchers.Main) { hosting.value = true }
                        authorizeMembership()
                        val token = relayHttpToken()
                        applyHostedLegacyAuth()
                        runCatching { h.serveHttp("0.0.0.0:$RELAY_HTTP_PORT", token) }
                            .recoverCatching { h.serveHttp("0.0.0.0:0", token) }
                        reannounceOwnRelay()
                    }
                }
            } else {
                reannounceOwnRelay()
            }
            syncWithContacts()
            // Catch learns that arrived during rebind.
            scheduleFabricRebindIfNeeded(activeFabricUrls())
        } catch (e: Throwable) {
            Log.e(TAG, "fabric rebind failed", e)
        } finally {
            fabricRebindInFlight = false
        }
    }

    /** QA driver only (DEBUG): wire a relay entry + make it the all-circles default — the same
     *  state a sealed announce builds, minus the announce. Prefs-file surgery from the harness
     *  raced the app's own rewrites (the classic silent no-relay leg); going through this API
     *  is authoritative and persists like any UI-adopted relay. [derp] mirrors the announce's
     *  `derp` field: without it the emulator has no addressing route to the stub's node id (no
     *  n0 record) and every iroh dial dies in discovery — refreshHavenFabric would also rewrite
     *  `haven.fabric` from the entries and wipe any hand-patched DERP set. */
    fun qaWireRelay(hex: String, urls: List<String>, token: String, derp: String = "") {
        val now = System.currentTimeMillis()
        relayEntries[hex] = RelayEntry(
            hex = hex, name = "QA wired", active = true, lastSeenMs = now, isS3 = false,
            httpUrls = urls, httpToken = token, addedAtMs = now,
            derpUrl = derp.trim().trimEnd('/'), ownerAdded = true,
        )
        val list = relayNodes.getOrPut("default") { RelayNodeMap.newList() }
        if (!list.contains(hex)) list.add(hex)
        defaultRelayHex = hex
        saveRelayNodes()
        if (derp.isNotBlank()) refreshHavenFabric()
        pollMailboxNow()
    }

    /**
     * Persist the relay table — but a save whose only difference from the last one written is
     * last-seen STAMPS goes through [relaySeenSaves] (≤1 write a minute). N relays restamping on
     * their own clocks, and the ~30 call sites that "save" after a no-op ensureRelayEntry (every
     * frame-19 echo), each used to rewrite + fsync all of haven.contacts: PrefsChurn measured 3–11
     * relay-table writes a minute AFTER the per-relay stamp throttle. Any structural change writes
     * at once and carries every pending stamp with it.
     */
    private fun saveRelayNodes(stampFlush: Boolean = false): Unit = synchronized(relaySaveLock) {
        noteRelayJoins()
        noteKeylessScope()
        val now = relayNow()
        val o = JSONObject()
        relayNodes.forEach { (k, v) -> o.put(k, JSONArray().apply { v.forEach { put(it) } }) }
        val entriesArr = JSONArray()
        // The same, minus the two LWW STAMPS: lastSeenMs, and addedAtMs (max-merged from every
        // re-announce — a host that re-announces its own relay with a fresh adoption stamp moved it
        // on every echo). Losing ≤1 min of either on a crash changes no decision.
        val entriesShape = StringBuilder()
        val shapes = HashMap<String, RelayEntry>()
        relayEntries.values.forEach { e ->
            val bare = e.copy(lastSeenMs = 0L, addedAtMs = 0L)
            shapes[e.hex] = bare
            entriesShape.append(bare.toString()).append('\n')
            entriesArr.put(RelayEntryCodec.encode(e))
        }
        val erasedArr = JSONArray()
        erasedRelays.values.forEach { r ->
            erasedArr.put(JSONObject().apply {
                put("hex", r.entry.hex); put("name", r.entry.name); put("isS3", r.entry.isS3)
                put("erasedAt", r.erasedAt); put("wasDefault", r.wasDefault)
                put("circles", JSONArray(r.circles))
                if (r.entry.httpUrls.isNotEmpty()) put("httpUrls", JSONArray(r.entry.httpUrls))
                if (r.entry.httpToken.isNotEmpty()) put("httpToken", r.entry.httpToken)
                if (r.entry.derpUrl.isNotEmpty()) put("derpUrl", r.entry.derpUrl)
            })
        }
        val forgotAtJson = JSONObject().apply { forgotAtRelays.forEach { (k, v) -> put(k, v) } }
        val clearedForgotJson = JSONObject().apply { clearedRelayForgets.forEach { (k, v) -> put(k, v) } }
        val suppressedJson = JSONArray().apply { suppressedRelays.forEach { put(it) } }.toString()
        val shape = listOf(o.toString(), suppressedJson, forgotAtJson.toString(), clearedForgotJson.toString(),
            entriesShape.toString(), erasedArr.toString(), defaultRelayHex).joinToString("\u0000")
        if (!stampFlush && shape == lastRelayShape) {
            when (val waitMs = relaySeenSaves.request(now)) {
                0L -> Unit
                WriteCoalescer.ALREADY_ARMED -> return@synchronized
                else -> {
                    val gen = relaySeenSaves.armedGeneration()
                    scope.launch { delay(waitMs); if (relaySeenSaves.takeDeferred(gen)) saveRelayNodes(stampFlush = true) }
                    return@synchronized
                }
            }
        }
        if (com.blaineam.haven.BuildConfig.DEBUG && lastRelayShape != null && shape != lastRelayShape) {
            // PrefsChurn evidence: say WHAT moved (relay + field names; never values — tokens).
            val moved = (shapes.keys + lastRelayEntryShapes.keys).mapNotNull { hex ->
                val a = lastRelayEntryShapes[hex]; val b = shapes[hex]
                when {
                    a == b -> null
                    a == null || b == null -> "${hex.take(8)}:${if (a == null) "added" else "removed"}"
                    else -> "${hex.take(8)}:" + RelayEntry::class.java.declaredFields.filter { f ->
                        f.isAccessible = true; f.get(a) != f.get(b) }.joinToString(",") { it.name }
                }
            }
            Log.d(TAG, "relay table write (structural): ${moved.ifEmpty { listOf("non-entry state") }.joinToString(" ")}")
        }
        lastRelayEntryShapes = shapes
        lastRelayShape = shape
        relaySeenSaves.wrote(now)
        // Write the new format and clear the legacy key (completes the migration).
        prefs.edit()
            .putString("relays", o.toString())
            .putString("relaysSuppressed", suppressedJson)
            .putString("relaysForgotAt", forgotAtJson.toString())
            .putString("relaysClearedForgot", clearedForgotJson.toString())
            .putString("relayDefault", defaultRelayHex)
            .remove("relayNodes").apply()
        // Both carry relay tokens and TURN passwords, so they are stored sealed.
        SecretPrefs.put(prefs, "contacts", "relayEntries", entriesArr.toString())
        SecretPrefs.put(prefs, "contacts", "relaysErased", erasedArr.toString())
    }

    /** Whether any circle has a mailbox configured — Haven relay node or S3 pool (UI indicator). */
    fun hasRelay(): Boolean = relayNodes.values.any { it.isNotEmpty() } || Presign.anyBootstrap()

    fun reset() {
        contacts.clear(); pending.clear(); blocked.clear(); ignoredRequests.clear()
        issuedInvites.clear(); acceptedInvites.clear(); foreignInviteKeys.clear(); inviteCheckedAt.clear()
        initiated.clear(); initiatedAt.clear(); saveInitiated()
        relayNodes.clear(); relayClients.clear(); relayHealth.clear(); seenMailbox.clear()
        runCatching { seenMailboxFile.delete() }   // a new identity must not inherit the seen-set
        RelayHistoryResync.resetJournal()   // …nor the relay-history resync's ingested journal
        HistoryHandoff.shared?.reset()   // …nor a run or key job it was sending for the old account
        invalidateListDigests()   // a fresh seen-set must re-list everything (no 204 short-circuit)
        relayEntries.clear(); suppressedRelays.clear(); forgotAtRelays.clear(); clearedRelayForgets.clear(); erasedRelays.clear(); defaultRelayHex = ""
        Presign.reset()
        CircleLock.reset()
        MultiPostGroups.clear()   // a new identity must not inherit the old multi-circle post index
        PostOutbox.wipe()
        HeldPostStore.wipe()   // …nor send a post the old one was still holding
        heldReofferedAt.clear()
        heldNearby.clear()
        AvatarStore.clear()
        DmRead.wipe()   // a new identity must not inherit read watermarks (or the old seed)
        relayActive.value = false
        activeCircle.value = DEFAULT_CIRCLE
        prefs.edit().clear().apply()
        runCatching { appContext.getSharedPreferences("haven.notified", Context.MODE_PRIVATE).edit().clear().apply() }
        notifiedWindow = null
        runCatching { stateFile.delete() }
        runCatching { sealedStateFile.delete() }
        runCatching { stateStore.deleteCopies() }
        runCatching { outbox.clear() }
        runCatching { legacyStateFile.delete() }
        runCatching { gcPrefs.edit().remove(HISTORY_MISSING).apply() }
        startedEmpty = false
        feedVersion.value++
    }

    val engine: HavenSocial get() = social

    // ---- Self-sync (multi-device convergence) accessors ----------------------------------
    //
    // The SelfSyncCoordinator runs inside pollMailbox() and reaches the relay transport + the
    // local stores through these. It is the Android counterpart of apple/HavenApp/SelfSync.swift;
    // all the surfaces it needs (private clients/health/relay set) are exposed here so the
    // coordinator stays a self-contained file.

    /** This device's account seed + node id (for sealing/slot keys). */
    val accountSeed: ByteArray get() = core.seed
    val accountBundle: ByteArray get() = core.bundle   // account PUBLIC bundle — opens rotated-key grants (§6)
    val accountNodeHex: String get() = core.nodeIdHex

    /** Every distinct adopted relay across all circles (public mirror of [allRelays]). */
    fun selfSyncRelays(): List<String> = allRelays()

    /** The relay node hexes that hold a given circle's mailbox (iOS RelayMailboxStore.relays(forCircle:)). */
    fun relaysForCircle(circleId: String): List<String> = relaysFor(circleId)

    /** What the composer pill says for [circleId] — derived from the REAL pending authored uploads
     *  ([authoredUploads]), not from connectivity alone. (The old SyncStatus could only ever answer
     *  SYNCED or LOCAL, so its "Syncing" branch was unreachable.) */
    fun syncBadge(circleId: String, p: UploadProgress = authoredUploads.value): SyncBadgeState =
        SyncBadgeState.derive(p, circleId, hostsRelay = false,
            hasRelay = relaysForCircle(circleId).isNotEmpty(),
            nearbyConnected = NearbyTransport.hasConnectedPeers(), online = internetActive.value)

    // ---- Authored-upload progress (the composer pill's source) ----------------------------------
    private val uploadLock = Any()
    private val upPending = HashMap<String, Int>()
    private val upRetrying = HashMap<String, Int>()
    private val upTotal = HashMap<String, Int>()
    private val upDone = HashMap<String, Int>()
    /** Compose-observable snapshot; only the pill reads it. */
    val authoredUploads = mutableStateOf(UploadProgress())

    private fun uploadStarted(circleId: String) {
        synchronized(uploadLock) {
            upPending.merge(circleId, 1, Int::plus)
            upTotal.merge(circleId, 1, Int::plus)
        }
        publishUploadProgress()
    }
    private fun uploadRetrying(circleId: String, on: Boolean) {
        synchronized(uploadLock) {
            val n = (upRetrying[circleId] ?: 0) + if (on) 1 else -1
            if (n > 0) upRetrying[circleId] = n else upRetrying.remove(circleId)
        }
        publishUploadProgress()
    }
    private fun uploadFinished(circleId: String, landed: Boolean) {
        synchronized(uploadLock) {
            val n = (upPending[circleId] ?: 1) - 1
            if (landed) upDone.merge(circleId, 1, Int::plus)
            if (n > 0) upPending[circleId] = n else {
                // The burst is over: the next post starts a fresh "Sending 1 of 1".
                upPending.remove(circleId); upTotal.remove(circleId); upDone.remove(circleId)
            }
        }
        publishUploadProgress()
    }
    /** The honest-progress UI's state for the QA dump (schema: docs/QA.md ▸ "Progress fields"),
     *  field-for-field with the Apple dump. Android is a history-handoff SOURCE only, never a
     *  target. */
    fun qaProgressJson(): JSONObject {
        val circle = activeCircle.value
        val p = authoredUploads.value
        val state = syncBadge(circle, p).dumpState
        val transfers = org.json.JSONArray()
        val downloading = downloadingMedia.toSet()
        for (ref in (downloading + waitingForSenderMedia.toSet()).sorted()) {
            val peer = synchronized(incomingLock) { incomingMedia[ref]?.let { it.got.size to it.total } }
            val relay = mediaRestoreProgress[ref]
            val row = JSONObject().put("ref", ref)
            when {
                peer != null -> row.put("got", peer.first).put("total", peer.second).put("lane", "peer")
                ref in downloading -> row.put("got", relay?.first ?: 0).put("total", relay?.second ?: 0).put("lane", "relay")
                else -> row.put("got", 0).put("total", 0).put("lane", "waitingForUpload")
            }
            transfers.put(row)
        }
        return JSONObject()
            .put("sync_badge", JSONObject()
                .put("circle", circle)
                .put("state", state)
                .put("pending_user_uploads", p.pending(circle))
                .put("pending_media", p.mediaPending(circle))
                .put("flush_done", p.sessionDoneByCircle[circle] ?: 0)
                .put("flush_total", p.sessionTotalByCircle[circle] ?: 0))
            // Every change of what the pill showed, newest last (≤ 20) — Apple parity.
            .put("sync_badge_history", badgeHistory.toJson())
            .put("media_transfers", transfers)
            .put("media_wanted_count", wantedMedia.count)
            .put("media_received_count", SyncMetrics.mediaIn.intValue)
            // Refs a placeholder shows as given up ("No longer available") — the e2e `progress`
            // step asserts a transfer that is still receiving bytes never lands here.
            .put("media_gave_up", org.json.JSONArray(unavailableMedia.toList().sorted()))
            .put("history_handoff", qaHandoffJson(HistoryHandoff.shared?.status() ?: HistoryHandoff.Status()))
            .put("relay_history", RelayHistoryResync.qaSnapshot())
    }

    private fun qaHandoffJson(h: HistoryHandoff.Status): JSONObject {
        val (role, state) = when (h.phase) {
            HistoryHandoff.Phase.IDLE -> "none" to "idle"
            HistoryHandoff.Phase.SENDING -> "source" to "sending"
            HistoryHandoff.Phase.CANCELLED -> "none" to "cancelled"
        }
        return JSONObject().put("role", role).put("state", state).put("done", h.done).put("total", h.total)
            .put("media_done", h.mediaDone).put("media_total", h.mediaTotal)
    }

    /** Snapshot taken ON Main at publish time, so the last publish always carries the latest counts. */
    /** Media blobs of posts/replies just authored, still headed for a relay: circle → refs. The
     *  event lands in well under a second; the photo or video is what takes time, and a pill that
     *  ignored it said "Synced" while the video was still uploading. Apple parity (in memory: a
     *  relaunch's leftover backfill is not something the user is watching). */
    private val authoredMediaByCircle = HashMap<String, MutableSet<String>>()
    private fun authoredMediaQueued(circleId: String, refs: List<String>) {
        val real = refs.filterNot { LocalMedia.isSynthetic(it) }
        if (real.isEmpty()) return
        synchronized(uploadLock) { authoredMediaByCircle.getOrPut(circleId) { LinkedHashSet() }.addAll(real) }
        publishUploadProgress()
    }
    private fun authoredMediaLanded(ref: String, circleId: String) {
        val changed = synchronized(uploadLock) {
            val set = authoredMediaByCircle[circleId] ?: return
            val removed = set.remove(ref)
            if (set.isEmpty()) authoredMediaByCircle.remove(circleId)
            removed
        }
        if (changed) publishUploadProgress()
    }

    /** The upload refs of everything [circleId] still shows, by post or comment id. */
    private fun shownMedia(circleId: String): Map<String, List<String>> {
        val feed = runCatching { social.feed(circleId, nowMs(), null) }.getOrDefault(emptyList())
        val all = feed.filterNot { it.unsent }.map { it.id to it.media } +
            feed.flatMap { it.comments }.filterNot { it.unsent }.map { it.id to it.media }
        return all.associate { (id, media) ->
            id to MediaVariants.allPreviews(media) + MediaVariants.allThumbs(media) + MediaVariants.uploadOrder(media)
        }
    }

    private val badgeHistory = SyncBadgeHistory()

    private fun publishUploadProgress() {
        scope.launch(Dispatchers.Main) {
            val p = synchronized(uploadLock) {
                UploadProgress(HashMap(upPending), HashMap(upRetrying), HashMap(upTotal), HashMap(upDone),
                    authoredMediaByCircle.mapValues { it.value.size })
            }
            if (authoredUploads.value != p) {
                authoredUploads.value = p
                if (BuildConfig.DEBUG) recordSyncBadge(activeCircle.value, p)
            }
        }
    }

    /** One pill change into the QA transition log (`sync_badge_history`). */
    private fun recordSyncBadge(circle: String, p: UploadProgress) {
        badgeHistory.record(circle, syncBadge(circle, p), p.totalPending(circle), System.currentTimeMillis())
    }

    /** Add a relay node to a circle's redundant set + persist (additive, never replaces). Used by self-sync. */
    fun selfSyncAddRelay(circleId: String, nodeHex: String) {
        val hex = nodeHex.trim().lowercase()
        if (hex.length != 64) return
        if (suppressedRelays.contains(hex) || !isRelayActive(hex)) return   // deactivated — don't auto-resurrect
        ensureRelayEntry(hex, isS3 = false, activate = false)
        val list = relayNodes.getOrPut(circleId) { RelayNodeMap.newList() }
        if (!list.contains(hex)) { list.add(hex); saveRelayNodes() }
    }

    // ---- Relay deletion LWW self-sync (iOS SelfSync + RelayHost parity) -------------------------

    /** Every relay we've forgotten with its deletion ms — self-synced (as `relay-removal:<hex>` = 8-byte
     *  LE ms) so a deletion PROPAGATES to my other devices. iOS `forgottenRelays`. */
    fun relayForgottenRecords(): Map<String, Long> = HashMap(forgotAtRelays)

    /** Relays we deliberately re-added (hex → re-add ms) — self-synced (as `relay-readd:<hex>` = 8-byte LE
     *  ms) so a sibling's stale deletion tombstone can't re-forget them. iOS `clearedRelayForgetRecords`. */
    fun relayClearedForgetRecords(): Map<String, Long> = HashMap(clearedRelayForgets)

    /** Apply a relay-deletion tombstone learned from another of my devices (LWW): forget the relay locally
     *  IFF the sibling's deletion is NEWER than our own adoption / re-add of it — so a deletion on one
     *  device drops the relay on all of them, but a device that legitimately RE-ADDED it later keeps it.
     *  A passive re-announce NEVER auto-resurrects it (only an explicit re-add newer than this delete).
     *  Idempotent. iOS `applyForgottenTombstone`. */
    fun applyRelayForgottenTombstone(nodeHex: String, atMs: Long) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        if (atMs <= 0L) return
        if (relayAddedAtMs(hex) > atMs) return                        // a newer local re-add wins
        if ((clearedRelayForgets[hex] ?: 0L) > atMs) return           // a newer local re-add CLEAR wins
        if ((forgotAtRelays[hex] ?: 0L) >= atMs) return               // already forgotten at/after this time
        relayEntries[hex]?.let { relayEntries[hex] = it.copy(active = false) }
        suppressedRelays.add(hex)
        forgotAtRelays[hex] = atMs
        clearedRelayForgets.remove(hex)   // stop re-broadcasting a clear this newer deletion supersedes
        forgetBackedUp(hex)
        saveRelayNodes()
        scope.launch {
            relayMutex(hex).withLock {
                runCatching { relayClients.remove(hex)?.close() }
                relayHealth.remove(hex)
            }
            withContext(Dispatchers.Main) { bumpRelays() }
        }
    }

    /** Apply a relay-deletion CLEAR (re-add) from another device — un-forget the relay so it can be
     *  re-learned (via the owner's re-announce / the additive circle record) — but ONLY when the re-add is
     *  NEWER than our local deletion (LWW). A re-add older than our forget loses and the relay stays gone.
     *  Idempotent. iOS `applyClearedRelayForget`. */
    fun applyRelayClearedForget(nodeHex: String, atMs: Long) {
        val hex = if (nodeHex.startsWith("s3:")) nodeHex else nodeHex.trim().lowercase()
        if (atMs <= 0L) return
        if ((forgotAtRelays[hex] ?: 0L) > atMs) return   // our local deletion is newer → the delete wins
        // Already cleared at/after this time and not currently forgotten → nothing to do.
        if (!suppressedRelays.contains(hex) && forgotAtRelays[hex] == null && (clearedRelayForgets[hex] ?: 0L) >= atMs) return
        suppressedRelays.remove(hex)
        forgotAtRelays.remove(hex)
        clearedRelayForgets[hex] = maxOf(clearedRelayForgets[hex] ?: 0L, atMs)
        saveRelayNodes()
        scope.launch(Dispatchers.Main) { bumpRelays() }
    }

    /** Roster-publish heal for self-sync refusals (desktop `poll_self_sync` parity): re-publish our
     *  device roster to every relay that 403'd this pass, so the NEXT pass converges instead of
     *  refusing forever. Rate-limited inside [healForbiddenRelays]; no-op when nothing refused.
     *  Without this the selfsync ladder's [noteRefused] calls were write-only on Android — only the
     *  MEDIA paths ever healed, so a device the relay had never seen 403'd self-sync indefinitely. */
    suspend fun selfSyncHealRefusals(): Boolean = healForbiddenRelays()

    /** Connect (cached) to a relay, honoring backoff. Public wrapper so the coordinator can list/get/put. */
    suspend fun selfSyncRelayClient(nodeHex: String): RelayClient? = relayClientFor(nodeHex)
    suspend fun selfSyncRelayFailed(nodeHex: String) = relayFailed(nodeHex)
    fun selfSyncRelayOk(nodeHex: String) = markRelayOk(nodeHex)

    // ---- Self-sync transport ladder (parity with the mailbox paths) --------------------------
    //
    // The coordinator's RelayTransport used relayClientFor ONLY, so a relay this device cannot
    // iroh-dial — an HTTP-only announce, a dial in backoff, our own hosted relay (self-dial
    // guard) — silently carried NO self-sync slots: two linked devices sharing only a friend's
    // relay never converged ("my devices each receive different things"). These rungs mirror the
    // devroster/mailbox ladder: own local store, then the signed-HTTP interface (httpAuthHeader —
    // per-request node-key signature, token folded in and never sent), with the iroh dial staying
    // the coordinator's first remote choice. A 403 routes through noteRefused → roster publish →
    // retry, never a URL backoff (the refusal IS the thing a roster publish fixes).

    /** Our own hosted relay's store for self-sync slots (no self-dial). Null unless we host [nodeHex]. */
    fun selfSyncLocalStore(nodeHex: String): uniffi.haven_ffi.RelayServerHandle? =
        relayHost?.takeIf { runCatching { it.nodeIdHex() }.getOrNull() == nodeHex }

    /** LIST self-sync slot keys over the relay's signed-HTTP interface. Null = no usable interface. */
    fun selfSyncHttpList(nodeHex: String, prefix: String): List<String>? {
        val entry = relayEntries[nodeHex] ?: return null
        val bases = httpUrlsFor(entry)
        if (bases.isEmpty()) { Log.d(TAG, "selfsync http-list: no usable base for ${nodeHex.take(8)}") }
        for (base in bases) {
            val r = relayHttpList(base, entry.httpToken, prefix)
            if (r.isSuccess) {
                markRelaySeen(nodeHex)
                Log.d(TAG, "selfsync http-list ${r.getOrNull()?.size ?: -1} keys via $base")
                return r.getOrNull()
            }
            if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "selfsync list"); return null }
            Log.d(TAG, "selfsync http-list failed via $base: ${r.exceptionOrNull()?.message}")
            markHttpUrlBad(base)
        }
        return null
    }

    /** GET one self-sync slot over the relay's signed-HTTP interface (null = miss or unreachable). */
    fun selfSyncHttpGet(nodeHex: String, key: String): ByteArray? {
        val entry = relayEntries[nodeHex] ?: return null
        for (base in httpUrlsFor(entry)) {
            val r = relayHttpGet(base, entry.httpToken, key)
            if (r.isSuccess) { markRelaySeen(nodeHex); return r.getOrNull() }
            if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "selfsync slot get"); return null }
            markHttpUrlBad(base)
        }
        return null
    }

    /** PUT one self-sync slot over the relay's signed-HTTP interface. */
    fun selfSyncHttpPut(nodeHex: String, key: String, data: ByteArray): Boolean {
        val entry = relayEntries[nodeHex] ?: return false
        for (base in httpUrlsFor(entry)) {
            val r = relayHttpPut(base, entry.httpToken, key, data)
            if (r.isSuccess) { markRelaySeen(nodeHex); return true }
            if (r.exceptionOrNull() is RelayForbidden) { noteRefused(nodeHex, "selfsync slot put"); return false }
            markHttpUrlBad(base)
        }
        return false
    }

    // ---- Local store mutation for self-sync apply() --------------------------------------

    /** Upsert a contact from a converged self-sync entry (no networking). A removed contact must not be
     *  resurrected by sync (contacts sync additive-only — the tombstone is what makes a delete stick). */
    fun selfSyncUpsertContact(c: Contact) {
        if (ContactRemovals.isRemoved(c.idHex)) return
        val idx = contacts.indexOfFirst { it.idHex == c.idHex }
        if (idx >= 0) {
            // A field another device leaves empty says nothing about the one held here.
            val held = contacts[idx]
            val next = c.copy(name = c.name.ifEmpty { held.name }, verifyHex = c.verifyHex.ifEmpty { held.verifyHex })
            if (held != next) { contacts[idx] = next; saveContacts() }
        } else {
            contacts.add(c); saveContacts()
        }
    }

    /** Remove a contact the converged state no longer holds (tombstoned on another device). */
    fun selfSyncRemoveContact(idHex: String) {
        if (contacts.removeAll { it.idHex == idHex }) saveContacts()
    }

    /** Block/unblock to reconcile the converged blocked set (no engine purge — pure list reconcile). */
    fun selfSyncSetBlocked(idHex: String, blockedNow: Boolean) {
        if (blockedNow) {
            if (blocked.none { it == idHex }) { blocked.add(idHex); saveBlocked() }
        } else {
            if (blocked.removeAll { it == idHex }) saveBlocked()
        }
    }

    /** A snapshot of contacts/blocked for the coordinator's currentLocal(). */
    fun selfSyncContactsSnapshot(): List<Contact> = contacts.toList()
    fun selfSyncBlockedSnapshot(): List<String> = blocked.toList()

    /** Persist the engine state + recompose the feed/circle UI after self-sync applied changes. */
    fun selfSyncDidApply() {
        reconcileSupersededCircles()   // an upgrade synced from another device may have superseded a circle
        persist()
        scope.launch(Dispatchers.Main) { feedVersion.value++; circlesVersion.value++ }
    }

    // ---- History hand-off + media keys (HistoryHandoff.kt / MediaKeysSender.kt) ----------

    /** Every destination that may hold [circleId]'s media, INCLUDING relays standing down after a
     *  refusal (which [relaysFor] leaves out): a relay nobody asked is not one that lacks the blob. */
    private fun itemKeyDestinations(circleId: String): List<String> {
        val own = LinkedHashSet<String>()
        relayNodes[circleId]?.let { own.addAll(RelayNodeMap.copy(it)) }
        val fallback = defaultRelayHex
        if (fallback.isNotEmpty() && circleInheritsRelay(circleId, fallback)) own.add(fallback)
        val all = LinkedHashSet<String>(own)
        for (list in relayNodes.values.toList()) all.addAll(RelayNodeMap.copy(list))
        if (fallback.isNotEmpty()) all.add(fallback)
        return all.filter { isRelayActive(it) && (it in own || !scopeRefused(it, circleId)) }
    }

    /**
     * One blob's content key, from whichever destination holds the blob, reading as little of it as
     * the destination allows (DECISIONS D27; core `find_item_key`). [unwrap] is the engine.
     * Anything that did not answer makes a blob nobody else had [ItemKeyResult.Unreachable].
     */
    internal suspend fun findItemKey(circleId: String, ref: String, unwrap: (ByteArray) -> ByteArray?): ItemKeyResult {
        if (LocalMedia.isSynthetic(ref)) return ItemKeyResult.Missing
        val maxWhole = LocalMedia.maxInMemoryBytes()
        var asked = 0
        var unanswered = false
        suspend fun ask(reader: ItemKeyLookup.Reader) =
            ItemKeyLookup.fromDestination(reader, ref, maxWhole, unwrap)
        val hosted = runCatching { relayHost?.nodeIdHex() }.getOrNull()
        val me = setOf(runCatching { social.myNodeHex() }.getOrDefault("").lowercase(),
            runCatching { social.myDeviceNodeHex() }.getOrDefault("").lowercase())
        val dests = itemKeyDestinations(circleId)
        // Our own hosted store first: no network at all.
        for (node in dests.sortedByDescending { it == hosted }) {
            try {
                if (hosted != null && node == hosted) {
                    asked++
                    ask(ItemKeyLookup.WholeReader { relayHost?.localGet(it) })?.let { return ItemKeyResult.Found(it) }
                    continue
                }
                if (node.startsWith("s3:")) {
                    val cfg = StorageStore.s3Config(appContext) ?: continue
                    asked++
                    ask(ItemKeyLookup.WholeReader { uniffi.haven_ffi.s3Get(cfg, it) })
                        ?.let { return ItemKeyResult.Found(it) }
                    continue
                }
                if (node.lowercase() in me) continue
                asked++
                if (relayStoodDown(node)) { unanswered = true; continue }
                var answered = false
                val entry = relayEntries[node]
                if (entry != null) {
                    for (base in httpUrlsFor(entry)) {
                        try {
                            val key = ask(object : ItemKeyLookup.Reader {
                                override suspend fun tail(key: String) =
                                    relayHttpGetTail(base, entry.httpToken, key).getOrThrow()
                                override suspend fun whole(key: String) =
                                    relayHttpGet(base, entry.httpToken, key).getOrThrow()
                            })
                            if (key != null) return ItemKeyResult.Found(key)
                            answered = true
                            break
                        } catch (e: RelayForbidden) {
                            noteRefused(node, "media key read")
                        } catch (e: java.io.IOException) {
                            markHttpUrlBad(base)
                        }
                    }
                }
                if (answered) continue
                // No HTTP door answered: the iroh lane reads whole blobs.
                val client = relayClientFor(node)
                if (client == null) { unanswered = true; continue }
                ask(ItemKeyLookup.WholeReader { key ->
                    // `get` folds a failure into "not held"; `has` surfaces it.
                    client.get(key) ?: if (client.has(key)) throw java.io.IOException("held but unread") else null
                })?.let { return ItemKeyResult.Found(it) }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.i("MediaKeys", "lookup ${ref.take(12)} on ${node.take(8)} did not answer: ${e.message}")
                unanswered = true
            }
        }
        // A refusal heals by publishing our roster; the next pass then gets an answer.
        if (unanswered) runCatching { healForbiddenRelays() }
        return if (unanswered || asked == 0) ItemKeyResult.Unreachable else ItemKeyResult.Missing
    }

    /** What the hand-off senders ask of the app. */
    internal val handoffHost: HandoffHost = object : HandoffHost {
        override fun ready() = this@HavenNet.ready && !HavenOffline.enabled
        override fun accountHex() = accountNodeHex.lowercase()
        override fun deviceHex() = DeviceKeyStore.deviceNodeHex().lowercase()
        override fun holdsAccountSeed() = !core.seedless
        override fun suspendHeavyIO() = HeavyWorkMonitor.current.suspendHeavyIO

        override suspend fun laneList(prefix: String) = SelfSyncCoordinator.laneList(prefix)
        override suspend fun laneGet(key: String) = SelfSyncCoordinator.laneGet(key)
        override suspend fun lanePut(key: String, data: ByteArray) = SelfSyncCoordinator.lanePut(key, data)

        override fun circleIds() = runCatching { social.circles().map { it.id } }.getOrDefault(emptyList())
        override fun accountDevices() =
            runCatching { social.deviceNodeIdsFor(accountNodeHex) }.getOrDefault(emptyList())

        override fun ingestOwnRoster(wire: ByteArray): Int {
            val status = runCatching { social.ingestRosterWireStatus(wire).toInt() }.getOrDefault(-1)
            if (status > 0) { persist(); resealAfterEpochChange() }
            return status
        }

        override fun historyEventCount(circleId: String) =
            runCatching { social.historyEventCount(circleId).toLong() }.getOrDefault(0L)

        override fun exportHistoryPage(circleId: String, beforeMs: Long, limit: Int) = runCatching {
            social.exportHistoryPage(circleId, beforeMs.toULong(), limit.toUInt()).also { durableKeyState() }
        }.onFailure { Log.w("HistoryHandoff", "export failed", it) }.getOrNull()

        override fun historyMediaRefs() =
            runCatching { social.historyMediaRefs(nowMs()).map { it.circleId to it.reference } }
                .getOrDefault(emptyList())

        override fun keptStoryMedia() =
            runCatching { KeptStoriesStore.all().flatMap { it.media } }.getOrDefault(emptyList())

        override fun localMediaSize(ref: String): Long? =
            if (LocalMedia.isSynthetic(ref)) null else LocalMedia.sizeOf(ref).takeIf { it > 0 }

        override fun sealMediaForHandoff(circleId: String, ref: String): File? {
            // Kept media is sealed at rest: open it file to file, then seal it to the circle's
            // CURRENT key, which the new device holds once its roster was taken in.
            val plain = LocalMedia.openForServing(ref) ?: return null
            val out = File(appContext.cacheDir, "handoff-${java.util.UUID.randomUUID()}.sealed")
            return try {
                val ok = runCatching { social.sealCircleMediaFile(circleId, plain.file.absolutePath, out.absolutePath) }
                    .getOrDefault(false)
                if (ok && out.exists()) out else { out.delete(); null }
            } finally {
                plain.release()
            }
        }

        override suspend fun findItemKey(circleId: String, ref: String) =
            this@HavenNet.findItemKey(circleId, ref) { tail -> runCatching { social.itemKeyFromTail(tail) }.getOrNull() }

        override fun sealItemKeys(device: String, entries: List<ByteArray>) =
            runCatching { social.sealItemKeys(device, entries) }.getOrNull()

        override fun nudgeMyDevices() {
            val me = DeviceKeyStore.deviceNodeHex().toByteArray(Charsets.UTF_8)
            for (t in myOtherDeviceTargets()) sendFrame(Wire.HISTORY_NUDGE, me, t)
        }
    }

    // ---- Self-sync nudge (debounced local-mutation push) ---------------------------------

    /** Debounce window for [selfSyncNudge] — long enough to coalesce a burst of edits (typing out a
     *  profile, pinning a few DMs) into ONE forced pass, short enough that the user's other devices
     *  see the change in seconds. */
    private const val SELF_SYNC_NUDGE_MS = 4_000L

    @Volatile private var selfSyncNudgeJob: Job? = null

    /**
     * A LOCAL mutation of self-sync-carried state just happened (profile/settings edit, circle
     * create/membership change, DM pin/read, retention change) — schedule ONE forced self-sync pass
     * in [SELF_SYNC_NUDGE_MS] so the edit reaches the user's other devices in seconds instead of
     * waiting out the periodic pollMailbox cadence (30s base, STRETCHED to minutes when idle).
     *
     * Coalescing: further mutations inside the window ride the already-scheduled shot (the timer is
     * NOT restarted, so a burst can't starve the push past the window). Fires ONLY on real local
     * mutations — sync-applied values go through applyingRemote/applySynced paths that never land
     * here — so an idle device schedules nothing and the adaptive-cadence heat work stands. The
     * forced pass pushes through MODERATE thermal (the user asked for this edit) but yields at
     * SEVERE+ — there the change rides the next periodic pass instead. The periodic cadence itself
     * is untouched.
     */
    fun selfSyncNudge() {
        if (!ready) return   // pre-start edits (onboarding) publish on the launch pollMailbox pass
        if (selfSyncNudgeJob?.isActive == true) return   // one shot already pending — this burst rides it
        selfSyncNudgeJob = scope.launch {
            delay(SELF_SYNC_NUDGE_MS)
            if (android.os.Build.VERSION.SDK_INT >= 29) {
                val pm = appContext.getSystemService(android.content.Context.POWER_SERVICE) as? android.os.PowerManager
                when (pm?.currentThermalStatus) {
                    android.os.PowerManager.THERMAL_STATUS_SEVERE,
                    android.os.PowerManager.THERMAL_STATUS_CRITICAL,
                    android.os.PowerManager.THERMAL_STATUS_EMERGENCY,
                    android.os.PowerManager.THERMAL_STATUS_SHUTDOWN -> return@launch
                    else -> {}
                }
            }
            runCatching { SelfSyncCoordinator.sync(social, force = true) }
        }
    }

    // ---- Demo seeding support (DEBUG-only; see DemoSeed.kt) ------------------------------
    //
    // These thin hooks let DemoSeed populate the same in-memory state the live handshake would,
    // without any networking. They are harmless in a real launch (only called when demo is on).

    /** True once [init] has run, so the seeder can drive the engine. */
    val isReady: Boolean get() = ready

    /** Register a synthetic contact (name + verified id) directly, as if a handshake completed. */
    fun demoAddContact(idHex: String, name: String, verifyHex: String) {
        if (idHex.isEmpty()) return
        if (contacts.none { it.idHex == idHex }) contacts.add(Contact(idHex, name, verifyHex))
    }

    /** Persist the engine state the seeder authored into (idempotent within a launch). */
    fun demoPersist() = persist()

    /** Present the seeded demo as a healthy, connected app for screenshots (no live node). */
    fun demoMarkConnected() {
        started.value = true
        internetActive.value = true
        relayActive.value = true
    }

    /** Recompose the feed/circle switcher after the seeder authored content. */
    fun demoRefresh() {
        bumpCircles()
        feedVersion.value++
    }
}

/** node-id hex = first 32 bytes of the bundle, lowercase hex (matches iOS nodeHex). */
fun nodeHex(bundle: ByteArray): String =
    bundle.take(32).joinToString("") { "%02x".format(it.toInt() and 0xFF) }

fun nowMs(): ULong = System.currentTimeMillis().toULong()

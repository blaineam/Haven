package com.blaineam.haven.core

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.telecom.DisconnectCause
import android.util.Log
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Haven's calls as first-class SYSTEM calls (docs/ANDROID-CALLS.md) — the Android counterpart of the
 * iOS CallKit provider, built on Jetpack `core-telecom` ([CallsManager]). The system (and through it
 * the car, Bluetooth headsets and the system call controls) learns that a Haven call exists, what state
 * it is in and where its audio goes. Haven still draws its own call screen and owns the media:
 * [CallManager] stays the single source of truth, this object only translates in both directions.
 *
 *  * UI / notification / voice-started calls go out through [place]: the call is added to Telecom
 *    ([CallsManager.addCall], direction OUTGOING) and the engine dials once Telecom has accepted it.
 *  * Incoming calls are reported with [reportIncoming] after the engine has started ringing; the
 *    existing full-screen notification remains the incoming UI.
 *  * Answer / reject / hang-up from the car or a headset drive the engine ([TelecomPolicy.Session]);
 *    engine connect / end drive the system.
 *  * Telecom is an ADDITION, never a dependency: if it is unavailable, refuses, or never answers the
 *    call falls back to the legacy direct path ([TelecomPolicy.Placer]).
 */
object TelecomCalls {
    private const val TAG = "TelecomCalls"

    @Volatile private var appContext: Context? = null
    @Volatile private var callsManager: CallsManager? = null
    @Volatile private var registered = false
    private val main = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val arbiter = TelecomPolicy.RouteArbiter()

    @Volatile private var session: TelecomPolicy.Session? = null
    @Volatile private var live: Live? = null

    /** The engine session id the live call was created for ("" while it was still unknown). */
    @Volatile private var boundSessionId = ""

    /** `elapsedRealtime` of the last engine end (0 = never): an incoming report moments after it is the caller giving up. */
    @Volatile private var lastEndedAt = 0L

    private class Pending(val others: List<String>, val name: String, val session: String?, val placer: TelecomPolicy.Placer)
    @Volatile private var pending: Pending? = null

    /** One call as Telecom holds it: the control handle once its scope is entered, and a latch that ends the scope. */
    private class Live {
        val control = CompletableDeferred<CallControlScope>()
        @Volatile var endpoints: List<CallEndpointCompat> = emptyList()
    }

    /** Register the app with Telecom (idempotent). Returns false when the platform refuses. */
    fun register(context: Context): Boolean {
        return runCatching {
            val ctx = context.applicationContext
            val cm = callsManager ?: CallsManager(ctx).also { callsManager = it }
            // Audio only, no hold: the engine has no hold state, so no capability that lets a car or
            // headset put a call into a state Haven cannot honour.
            cm.registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE)
            // Builds before core-telecom registered their own ConnectionService account; that class is gone,
            // so drop the orphaned registration (harmless if there is none).
            runCatching {
                (ctx.getSystemService(Context.TELECOM_SERVICE) as android.telecom.TelecomManager).unregisterPhoneAccount(
                    android.telecom.PhoneAccountHandle(
                        android.content.ComponentName(ctx.packageName, "com.blaineam.haven.core.HavenTelecomService"),
                        TelecomPolicy.ACCOUNT_ID))
            }
            appContext = ctx
            registered = true
            true
        }.getOrElse {
            Log.w(TAG, "Telecom registration refused (${it.javaClass.simpleName}) — calls use the direct path: ${it.message}")
            registered = false
            false
        }
    }

    // ---------------------------------------------------------------- outgoing

    /**
     * Start an outgoing call through Telecom. True = Telecom owns the start (the engine dials once
     * Telecom has accepted the call, or via the fallback); false = not applicable, the caller dials
     * directly. Never true for "add people to the live call" or a duplicate tap.
     */
    fun place(others: List<String>, name: String, session: String?): Boolean {
        if (appContext == null || callsManager == null) return false
        if (!registered || others.isEmpty()) return false
        if (CallManager.callInProgress) return false
        if (pending != null) return true            // a second tap while the first is placing: swallow
        if (this.session?.ended == false) return false
        lateinit var placer: TelecomPolicy.Placer
        val gateway = object : TelecomPolicy.Gateway {
            override fun placeCall(token: Long) { addOutgoing(placer, others, name, session) }
            override fun schedule(delayMs: Long, block: () -> Unit) { main.postDelayed(block, delayMs) }
            override fun dialDirect() {
                pending = null
                Log.w(TAG, "Telecom did not take the call — dialing directly")
                CallManager.startCallDirect(others, name, session)
            }
        }
        placer = TelecomPolicy.Placer(gateway)
        pending = Pending(others, name, session, placer)
        placer.place()
        return true
    }

    private fun addOutgoing(placer: TelecomPolicy.Placer, others: List<String>, name: String, sessionId: String?) {
        val cm = callsManager ?: throw IllegalStateException("not registered")
        val l = Live()
        var entered = false
        scope.launch {
            try {
                cm.addCall(
                    attributes(name, others.first(), CallAttributesCompat.DIRECTION_OUTGOING),
                    onAnswer = { },                                  // an outgoing call is never answered here
                    onDisconnect = { onSystemEnded(it) },
                    onSetActive = { },                               // no hold, so Telecom never needs to re-activate
                    onSetInactive = { },
                ) {
                    // The block returns at once; the call lives until [disconnect] ends this scope.
                    entered = true
                    l.control.complete(this)
                    launch {
                        val p = pending
                        if (p == null || !placer.onConnectionRequested()) {
                            // The fallback already dialed (or this is a stray add) — never a second call.
                            disconnect(DisconnectCause(DisconnectCause.CANCELED))
                            return@launch
                        }
                        pending = null
                        attach(l, outgoing = true)
                        watchEndpoints(l)
                        CallManager.startCallDirect(p.others, p.name, p.session)
                    }
                }
            } catch (e: Throwable) {
                if (!entered) {
                    Log.w(TAG, "Telecom refused the outgoing call (${e.javaClass.simpleName}): ${e.message}")
                    placer.onRefused()
                } else if (e !is kotlinx.coroutines.CancellationException) {
                    Log.w(TAG, "Telecom call scope ended with ${e.javaClass.simpleName}: ${e.message}")
                }
            } finally {
                if (live === l) live = null
            }
        }
    }

    // ---------------------------------------------------------------- incoming

    /** The engine just started ringing — tell Telecom. The notification already rings the phone. */
    fun reportIncoming() {
        val cm = callsManager ?: return
        if (!registered) return
        session?.takeIf { !it.ended }?.let { liveSession ->
            // The same call is already in Telecom's hands (a duplicate report): nothing to do. A live
            // connection for a DIFFERENT call is stale — its end event never arrived — so end it and offer this one.
            if (boundSessionId == CallManager.liveSessionId) return
            Log.w(TAG, "stale Telecom session from an earlier call — ending it before reporting the new one")
            liveSession.onEngineEnded(TelecomPolicy.End.CANCELED)
        }
        val l = Live()
        var entered = false
        scope.launch {
            try {
                cm.addCall(
                    attributes(CallManager.peerName.value, "call", CallAttributesCompat.DIRECTION_INCOMING),
                    onAnswer = { session?.onSystemAnswer() },        // the car / headset / system answered
                    onDisconnect = { onSystemEnded(it) },
                    onSetActive = { },
                    onSetInactive = { },
                ) {
                    entered = true
                    l.control.complete(this)
                    launch {
                        if (!admitIncoming(l)) { disconnect(DisconnectCause(DisconnectCause.CANCELED)); return@launch }
                        watchEndpoints(l)
                    }
                }
            } catch (e: Throwable) {
                if (!entered) Log.w(TAG, "incoming call not reported to Telecom (${e.javaClass.simpleName}): ${e.message}")
                else if (e !is kotlinx.coroutines.CancellationException) Log.w(TAG, "Telecom call scope ended with ${e.javaClass.simpleName}: ${e.message}")
            } finally {
                if (live === l) live = null
            }
        }
    }

    /** Telecom accepted the incoming call: apply the same tolerance rules as before and build the session. */
    private fun admitIncoming(l: Live): Boolean {
        val sinceEnd = lastEndedAt.takeIf { it > 0 }?.let { SystemClock.elapsedRealtime() - it }
        val verdict = TelecomPolicy.decideIncoming(
            engineLive = CallManager.telecomLive || CallManager.callInProgress,
            hasLiveSession = false,
            sameCall = false,
            msSinceEnd = sinceEnd,
        )
        Log.i(TAG, "incoming call accepted by Telecom: $verdict (engineLive=${CallManager.telecomLive} ringing=${CallManager.ringing.value} sinceEnd=${sinceEnd}ms)")
        if (verdict == TelecomPolicy.IncomingVerdict.REFUSE_GONE || verdict == TelecomPolicy.IncomingVerdict.REFUSE_DUPLICATE) return false
        // A self-managed call draws and rings nothing: make sure the notification + ring are up. Idempotent —
        // the engine already started them when the invite arrived.
        if (CallManager.ringing.value) appContext?.let { IncomingCallUi.ring(it, CallManager.peerName.value) }
        val s = attach(l, outgoing = false)
        if (verdict == TelecomPolicy.IncomingVerdict.ACCEPT_WITH_GRACE) {
            // The engine's state had not caught up: trust the call briefly, then drop it if nothing is live.
            main.postDelayed({
                if (!CallManager.telecomLive && !CallManager.callInProgress) {
                    Log.i(TAG, "grace expired with no live call — ending the unverified Telecom call")
                    s.onEngineEnded(TelecomPolicy.End.CANCELED)
                }
            }, TelecomPolicy.GRACE_MS)
        }
        return true
    }

    // ---------------------------------------------------------------- system → engine

    /** Telecom ended the call (hang up from the car, headset or system controls, or a reject while ringing). */
    private fun onSystemEnded(cause: DisconnectCause) {
        val s = session ?: return
        if (cause.code == DisconnectCause.REJECTED && !s.active && !s.outgoing) s.onSystemReject() else s.onSystemDisconnect()
    }

    // ---------------------------------------------------------------- engine → system

    /** The call connected (answered here, or the far end accepted). */
    fun onEngineActive() { session?.onEngineActive() }

    /** The call ended for [end]; also drops a placement that never produced a call. */
    fun onEngineEnded(end: TelecomPolicy.End) {
        lastEndedAt = SystemClock.elapsedRealtime()
        session?.onEngineEnded(end)
        pending = null
        arbiter.reset()
    }

    // ---------------------------------------------------------------- audio route

    /** Haven picked a route (media start default, or the speaker button): tell the system the same. */
    fun mirrorSpeaker(speaker: Boolean) {
        val l = live ?: return
        if (session?.ended != false) return
        val endpoints = l.endpoints
        val mask = endpoints.fold(0) { acc, e -> acc or routeOf(e) }
        val route = TelecomPolicy.routeForSpeaker(speaker, mask)
        arbiter.request(route)
        val target = endpoints.firstOrNull { routeOf(it) == route } ?: return
        scope.launch { runCatching { l.control.await().requestEndpointChange(target) } }
    }

    /** Collect the call's endpoints and adopt a route the SYSTEM picked (the car's screen, system controls). */
    private fun CallControlScope.watchEndpoints(l: Live) {
        val control = this
        control.launch { runCatching { control.availableEndpoints.collect { l.endpoints = it } } }
        control.launch {
            runCatching {
                control.currentCallEndpoint.collect { ep ->
                    arbiter.onSystemRoute(routeOf(ep))?.let { CallManager.adoptSystemRoute(it) }
                }
            }
        }
    }

    private fun routeOf(e: CallEndpointCompat): Int = when (e.type) {
        CallEndpointCompat.TYPE_EARPIECE -> TelecomPolicy.ROUTE_EARPIECE
        CallEndpointCompat.TYPE_BLUETOOTH -> TelecomPolicy.ROUTE_BLUETOOTH
        CallEndpointCompat.TYPE_WIRED_HEADSET -> TelecomPolicy.ROUTE_WIRED_HEADSET
        CallEndpointCompat.TYPE_SPEAKER -> TelecomPolicy.ROUTE_SPEAKER
        else -> 0
    }

    // ---------------------------------------------------------------- call plumbing

    private fun attributes(name: String, peer: String, direction: Int) = CallAttributesCompat(
        displayName = name.ifBlank { "Haven" },
        address = Uri.fromParts("sip", "$peer@haven", null),
        direction = direction,
        callType = CallAttributesCompat.CALL_TYPE_AUDIO_CALL,
        callCapabilities = 0,
    )

    private fun attach(l: Live, outgoing: Boolean): TelecomPolicy.Session {
        val engine = object : TelecomPolicy.Engine {
            override fun accept() { CallManager.accept() }
            override fun decline() { CallManager.decline() }
            override fun hangup() { CallManager.hangup() }
        }
        val s = TelecomPolicy.Session(ControlPort(l, outgoing), engine, outgoing)
        session = s
        live = l
        boundSessionId = CallManager.liveSessionId
        // The engine may already be connected if the user answered in-app before Telecom got here.
        if (CallManager.inCall.value) s.onEngineActive()
        return s
    }

    /** Pushes the session's state changes to Telecom through the call's control scope. */
    private class ControlPort(private val l: Live, private val outgoing: Boolean) : TelecomPolicy.Port {
        override fun setDialing() = Unit        // an outgoing addCall already starts in the dialing state
        override fun setRinging() = Unit        // an incoming addCall already starts in the ringing state
        override fun setActive() {
            scope.launch {
                runCatching {
                    val c = l.control.await()
                    if (outgoing) c.setActive() else c.answer(CallAttributesCompat.CALL_TYPE_AUDIO_CALL)
                }.onFailure { Log.w(TAG, "Telecom setActive failed: ${it.javaClass.simpleName}") }
            }
        }
        override fun setDisconnected(causeCode: Int) {
            scope.launch {
                runCatching { l.control.await().disconnect(DisconnectCause(causeCode)) }
                    .onFailure { Log.w(TAG, "Telecom disconnect failed: ${it.javaClass.simpleName}") }
            }
        }
        override fun destroy() = Unit     // disconnect() above ends the call's scope
    }

    /** JVM-test seam: forget everything (state is process-wide). */
    internal fun resetForTest() {
        registered = false; appContext = null; callsManager = null; session = null; live = null; pending = null; arbiter.reset()
        boundSessionId = ""; lastEndedAt = 0L
    }
}

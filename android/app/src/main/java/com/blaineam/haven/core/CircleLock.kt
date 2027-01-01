package com.blaineam.haven.core

import android.content.Context
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.compose.runtime.mutableStateOf
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity

/**
 * Per-circle Face/fingerprint lock (parity with the iOS biometric circle lock). A locked circle's
 * feed is hidden until the user authenticates. An unlock lasts while Haven is in front: leaving the
 * app for longer than [RELOCK_GRACE_MS] re-locks every circle (iOS re-locks on backgrounding; the
 * short grace only absorbs Android's own round trips — the device-credential screen, a photo picker,
 * the share sheet — which take the app to the background on Android but not on iOS).
 *
 * Fails CLOSED: before [init] has run, every circle reads as locked — the answer that hides
 * content rather than the one that reveals it.
 */
object CircleLock {
    /** How long Haven may sit in the background before unlocked circles lock again. */
    const val RELOCK_GRACE_MS = 10_000L

    /** Elapsed-realtime ms when the app last left the foreground, or null while it is in front. */
    @Volatile private var backgroundSinceMs: Long? = null

    /** Pure rule, for tests: re-lock when the app was away for at least the grace period. */
    internal fun shouldRelock(backgroundSinceMs: Long?, nowMs: Long, graceMs: Long = RELOCK_GRACE_MS): Boolean =
        backgroundSinceMs != null && nowMs - backgroundSinceMs >= graceMs

    /** The app left the foreground (MainActivity.onStop, not for a configuration change). */
    fun onBackground(nowMs: Long = android.os.SystemClock.elapsedRealtime()) {
        if (backgroundSinceMs == null) backgroundSinceMs = nowMs
    }

    /** The app came back (MainActivity.onStart): re-lock everything if it was away past the grace. */
    fun onForeground(nowMs: Long = android.os.SystemClock.elapsedRealtime()) {
        val since = backgroundSinceMs
        backgroundSinceMs = null
        if (shouldRelock(since, nowMs)) relockAll()
    }

    /** Forget every session unlock (iOS `BiometricGate.relockAll`). */
    fun relockAll() {
        synchronized(unlocked) { if (unlocked.isEmpty()) return; unlocked.clear() }
        version.value++
    }

    private lateinit var prefs: android.content.SharedPreferences
    private val unlocked = HashSet<String>()           // session-unlocked circle ids
    val version = mutableStateOf(0)                     // bump to recompose gated screens

    fun init(context: Context) {
        if (this::prefs.isInitialized) return
        prefs = context.applicationContext.getSharedPreferences("haven.locks", Context.MODE_PRIVATE)
    }

    private val ready get() = this::prefs.isInitialized
    private fun locked(): MutableSet<String> =
        if (!ready) mutableSetOf() else prefs.getStringSet("locked", emptySet())!!.toMutableSet()

    fun isLocked(circleId: String): Boolean = !ready || locked().contains(circleId)

    /** Pure rule behind [hidesContent]: a DM is hidden when its own thread is locked OR the Messages tab
     *  (which is the default circle's lock) is. */
    internal fun contentHidden(circleId: String, isLocked: (String) -> Boolean): Boolean =
        isLocked(circleId) || (circleId.startsWith("dm:") && isLocked(DEFAULT_CIRCLE))

    /** Must this conversation's name, text and existence stay out of notifications, share tiles, the
     *  car and Assistant? True for a locked circle, a locked thread, and every DM while the Messages
     *  tab is locked (the same rule the Activity bell follows). Fails closed before [init]. */
    fun hidesContent(circleId: String): Boolean = contentHidden(circleId, ::isLocked)
    fun needsUnlock(circleId: String): Boolean =
        isLocked(circleId) && synchronized(unlocked) { !unlocked.contains(circleId) }

    /**
     * Change a circle's lock from the UI. Turning it on applies at once; turning it off first asks the
     * device owner, so whoever holds the unlocked phone cannot simply switch the lock off.
     */
    fun requestLocked(context: Context, circleId: String, on: Boolean) {
        val activity = context as? FragmentActivity
        when (CircleLockPolicy.change(isLocked(circleId), on, hasScreenLock(context), canAsk = activity != null)) {
            CircleLockPolicy.Change.NONE, CircleLockPolicy.Change.REFUSE -> return
            CircleLockPolicy.Change.APPLY -> setLocked(context, circleId, on)
            CircleLockPolicy.Change.REQUIRES_AUTHENTICATION ->
                activity?.let { authenticate(it, circleId) { setLocked(context, circleId, false) } }
        }
    }

    /**
     * Rename or leave a circle, or change its relays or members, from its management screen: on a circle with a
     * lock the device owner is asked first. [context] has to be the activity's own, not a dialog's.
     */
    fun manage(context: Context, circleId: String, change: () -> Unit) {
        val activity = context as? FragmentActivity
        when (CircleLockPolicy.manage(isLocked(circleId), hasScreenLock(context), canAsk = activity != null)) {
            CircleLockPolicy.Change.NONE, CircleLockPolicy.Change.REFUSE -> return
            CircleLockPolicy.Change.APPLY -> change()
            CircleLockPolicy.Change.REQUIRES_AUTHENTICATION -> activity?.let { authenticate(it, circleId, change) }
        }
    }

    private fun hasScreenLock(context: Context): Boolean =
        context.getSystemService(android.app.KeyguardManager::class.java)?.isDeviceSecure != false

    /** Applies the change with no check, so it stays private: every screen goes through [requestLocked]. */
    private fun setLocked(context: Context, circleId: String, on: Boolean) {
        if (!ready) return
        val s = locked()
        if (on) s.add(circleId) else { s.remove(circleId); synchronized(unlocked) { unlocked.add(circleId) } }
        prefs.edit().putStringSet("locked", s).apply()
        version.value++
        // A circle that just became locked must drop out of the share sheet's Direct Share row for
        // the same reason it drops out of search: a locked circle hides that it exists, which a tile
        // bearing its name in every other app's share sheet would not.
        // Locking the Messages tab (the default circle's lock) hides every DM tile at once, so republish.
        if (on && circleId != DEFAULT_CIRCLE) ShareShortcuts.remove(context, circleId) else ShareShortcuts.refresh(context)
    }

    fun markUnlocked(circleId: String) { synchronized(unlocked) { unlocked.add(circleId) }; version.value++ }

    /**
     * Class 3 (strong) biometrics or the device PIN/pattern/password. Android 10 cannot combine
     * BIOMETRIC_STRONG with DEVICE_CREDENTIAL (androidx.biometric rejects it below API 30), so there the
     * platform's biometric-or-credential pair is used — the device credential remains the fallback.
     */
    internal fun authenticators(sdk: Int = android.os.Build.VERSION.SDK_INT): Int =
        if (sdk >= 30) BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL
        else BiometricManager.Authenticators.BIOMETRIC_WEAK or BiometricManager.Authenticators.DEVICE_CREDENTIAL

    /** True if the device can do biometric (or device-credential) auth. */
    fun canAuth(context: Context): Boolean =
        BiometricManager.from(context).canAuthenticate(authenticators()) == BiometricManager.BIOMETRIC_SUCCESS

    /** Prompt for biometric/device-credential auth; calls [onSuccess] when the user passes. */
    fun authenticate(activity: FragmentActivity, circleId: String, onSuccess: () -> Unit) {
        val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    markUnlocked(circleId); onSuccess()
                }
            })
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("Unlock this circle")
            .setSubtitle("Haven locked this circle on this device")
            .setAllowedAuthenticators(authenticators())
            .build()
        runCatching { prompt.authenticate(info) }
    }

    /**
     * One-shot device-credential check for sensitive screens that are not a circle (the seed QR, the
     * link-a-device QR). Never marks anything unlocked. Fails closed: when the device cannot
     * authenticate (no screen lock set), [onSuccess] is not called.
     */
    fun authenticateDevice(activity: FragmentActivity, title: String, subtitle: String, onSuccess: () -> Unit) {
        if (!canAuth(activity)) return
        val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) { onSuccess() }
            })
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(authenticators())
            .build()
        runCatching { prompt.authenticate(info) }
    }

    fun reset() {
        synchronized(unlocked) { unlocked.clear() }
        if (this::prefs.isInitialized) prefs.edit().clear().commit()
        version.value++
    }
}

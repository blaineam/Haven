package com.blaineam.haven.core

import android.content.Context
import android.util.Log
import com.blaineam.haven.BuildConfig
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import androidx.core.app.NotificationManagerCompat

/**
 * Optional, opt-in FCM wake-up (default OFF). See [FcmPolicy] for the privacy model and
 * docs/NOTIFICATIONS.md for the owner's setup. Everything here degrades to a no-op: no Firebase values
 * in the build, no Play services, or the user has not opted in → Firebase is never initialised and
 * [ConnectionService] carries delivery exactly as before.
 */
object FcmPush {
    private const val TAG = "FcmPush"

    fun isEnabled(ctx: Context): Boolean =
        ctx.getSharedPreferences(FcmPolicy.PREF, Context.MODE_PRIVATE).getBoolean(FcmPolicy.KEY, false)

    fun configured(): Boolean = FcmPolicy.configured(
        BuildConfig.FCM_PROJECT_ID, BuildConfig.FCM_APP_ID, BuildConfig.FCM_API_KEY, BuildConfig.FCM_SENDER_ID)

    fun playServices(ctx: Context): Boolean = runCatching {
        GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(ctx) == ConnectionResult.SUCCESS
    }.getOrDefault(false)

    /** Whether this build + phone CAN do FCM at all (drives whether Settings offers the switch). */
    fun available(ctx: Context): Boolean = configured() && playServices(ctx)

    fun setEnabled(ctx: Context, on: Boolean) {
        ctx.getSharedPreferences(FcmPolicy.PREF, Context.MODE_PRIVATE).edit().putBoolean(FcmPolicy.KEY, on).apply()
        if (on) sync(ctx) else { removeRegistration(ctx); disable(ctx) }
    }

    // ---- What the relay holds for this device (kept so a removal can be retried on a later launch) ----
    private const val TOKEN_KEY = "token"
    private const val AT_KEY = "registeredAt"
    private const val PENDING_KEY = "pendingRemovals"
    private const val TRIES_KEY = "removalTries"      // token -> "attempts,lastTryMs"
    private const val LEGACY_DONE_KEY = "legacyCleanupDone"
    private val lock = Any()
    private fun prefs(ctx: Context) = ctx.applicationContext.getSharedPreferences(FcmPolicy.PREF, Context.MODE_PRIVATE)

    private fun notificationsAllowed(ctx: Context): Boolean =
        runCatching { NotificationManagerCompat.from(ctx).areNotificationsEnabled() }.getOrDefault(true)

    /** [HavenNet.registerAndroidPushToken] sent `token` to the relay: remember it, and drop any removal queued for it. If
     *  Google rotated the token, the old one is no longer ours: queue its removal. */
    fun noteRegistered(ctx: Context, token: String) = synchronized(lock) {
        val p = prefs(ctx)
        val previous = p.getString(TOKEN_KEY, null)
        var pending = FcmPolicy.cancelRemoval(p.getStringSet(PENDING_KEY, emptySet())!!.toSet(), token)
        if (previous != null && previous != token) pending = FcmPolicy.queueRemoval(pending, previous)
        p.edit().putString(TOKEN_KEY, token).putLong(AT_KEY, System.currentTimeMillis())
            .putStringSet(PENDING_KEY, pending).apply()
        flushRemovals(ctx)   // what is still owed (a rotated old token) goes now; this token's own removal is cancelled above
    }

    private fun tries(p: android.content.SharedPreferences): org.json.JSONObject =
        runCatching { org.json.JSONObject(p.getString(TRIES_KEY, "{}")!!) }.getOrDefault(org.json.JSONObject())

    /** Notifications are off (switch, or the OS permission): queue the registered token for removal and send it. */
    private fun removeRegistration(ctx: Context) {
        synchronized(lock) {
            val p = prefs(ctx)
            val t = p.getString(TOKEN_KEY, null)
            if (t != null) {
                p.edit().putStringSet(PENDING_KEY, FcmPolicy.queueRemoval(p.getStringSet(PENDING_KEY, emptySet())!!.toSet(), t))
                    .remove(TOKEN_KEY).remove(AT_KEY).apply()
            }
        }
        flushRemovals(ctx)
    }

    /** Send every removal still owed to the relay; one it did not definitively answer stays queued. */
    fun flushRemovals(ctx: Context) {
        if (HavenOffline.enabled) return
        val now = System.currentTimeMillis()
        val due = synchronized(lock) {
            val p = prefs(ctx)
            val tr = tries(p)
            p.getStringSet(PENDING_KEY, emptySet())!!.toSet().filter { t ->
                val (n, last) = tr.optString(t, "0,0").split(",").let { (it.getOrNull(0)?.toIntOrNull() ?: 0) to (it.getOrNull(1)?.toLongOrNull() ?: 0L) }
                FcmPolicy.sendDue(n, last, now).also { ok ->
                    // Out of attempts: give up (the relay's own expiry removes the row).
                    if (!ok && n >= FcmPolicy.MAX_ATTEMPTS) {
                        p.edit().putStringSet(PENDING_KEY, p.getStringSet(PENDING_KEY, emptySet())!!.toSet() - t)
                            .putString(TRIES_KEY, tr.apply { remove(t) }.toString()).apply()
                    }
                }
            }
        }
        for (t in due) HavenNet.unregisterAndroidPushToken(t) { settled ->
            synchronized(lock) {
                val p = prefs(ctx)
                val pending = p.getStringSet(PENDING_KEY, emptySet())!!.toSet()
                if (t !in pending) return@synchronized   // registered again meanwhile: nothing to record
                val tr = tries(p)
                if (settled) {
                    p.edit().putStringSet(PENDING_KEY, pending - t).putString(TRIES_KEY, tr.apply { remove(t) }.toString()).apply()
                } else {
                    val n = (tr.optString(t, "0,0").split(",").getOrNull(0)?.toIntOrNull() ?: 0) + 1
                    p.edit().putString(TRIES_KEY, tr.apply { put(t, "$n,${System.currentTimeMillis()}") }.toString()).apply()
                }
            }
        }
    }

    /** On return to the foreground: renew a week-old registration, and notice a revoked permission. */
    fun syncIfDue(ctx: Context) {
        val p = prefs(ctx)
        val registered = p.getString(TOKEN_KEY, null) != null
        val hadPending = p.getStringSet(PENDING_KEY, emptySet())!!.isNotEmpty()
        val due = FcmPolicy.reRegistrationDue(registered, hadPending, p.getLong(AT_KEY, 0L), System.currentTimeMillis())
        if (registered && (due || !notificationsAllowed(ctx)) || (isEnabled(ctx) && due) || legacyCleanupDue(ctx)) sync(ctx)
        else flushRemovals(ctx)
    }

    /** Idempotent: (re)initialise Firebase and register the current token when opted in. Safe to call
     *  on every launch; does nothing (and touches no Firebase class) when it should not run. If a
     *  registration exists but should not (switch off, permission revoked), it is removed instead. */
    fun sync(ctx: Context) {
        if (HavenOffline.enabled) return
        val hasRegistration = prefs(ctx).getString(TOKEN_KEY, null) != null
        when (FcmPolicy.decide(isEnabled(ctx), configured(), playServices(ctx), notificationsAllowed(ctx), hasRegistration)) {
            FcmPolicy.Decision.NOTHING -> { flushRemovals(ctx); legacyCleanup(ctx); return }
            FcmPolicy.Decision.UNREGISTER -> { removeRegistration(ctx); disable(ctx); return }
            // Registering: a removal queued for this very token is cancelled by noteRegistered, which then
            // flushes the rest. Flushing first would remove a device the user just turned back on.
            FcmPolicy.Decision.REGISTER -> Unit
        }
        runCatching {
            if (FirebaseApp.getApps(ctx).isEmpty()) {
                FirebaseApp.initializeApp(ctx, FirebaseOptions.Builder()
                    .setProjectId(BuildConfig.FCM_PROJECT_ID)
                    .setApplicationId(BuildConfig.FCM_APP_ID)
                    .setApiKey(BuildConfig.FCM_API_KEY)
                    .setGcmSenderId(BuildConfig.FCM_SENDER_ID)
                    .build())
            }
            val fm = FirebaseMessaging.getInstance()
            fm.isAutoInitEnabled = true
            fm.token.addOnSuccessListener { token -> if (!token.isNullOrEmpty()) HavenNet.registerAndroidPushToken(token) }
        }.onFailure { Log.w(TAG, "FCM init failed (${it.javaClass.simpleName}) — staying on the foreground service") }
    }

    private fun legacyCleanupDue(ctx: Context): Boolean {
        val p = prefs(ctx)
        return FcmPolicy.legacyCleanupNeeded(p.contains(FcmPolicy.KEY), isEnabled(ctx), p.getString(TOKEN_KEY, null) != null,
            p.getBoolean(LEGACY_DONE_KEY, false)) && configured() && playServices(ctx)
    }

    /** A phone that switched notifications off before this version kept the token it registered: if Google
     *  still gives one, take it off the relay once, then drop it. Runs only where the owner once used the switch. */
    /** The cleanup asks Google for a token at most once per process: a failed request is asked again on the
     *  next launch (it is only marked done when it ran), not on every foreground. */
    @Volatile private var legacyCleanupAttempted = false

    private fun legacyCleanup(ctx: Context) {
        if (legacyCleanupAttempted || !legacyCleanupDue(ctx)) return
        legacyCleanupAttempted = true
        runCatching {
            if (FirebaseApp.getApps(ctx).isEmpty()) {
                FirebaseApp.initializeApp(ctx, FirebaseOptions.Builder()
                    .setProjectId(BuildConfig.FCM_PROJECT_ID).setApplicationId(BuildConfig.FCM_APP_ID)
                    .setApiKey(BuildConfig.FCM_API_KEY).setGcmSenderId(BuildConfig.FCM_SENDER_ID).build())
            }
            FirebaseMessaging.getInstance().token.addOnSuccessListener { token ->
                // Google answers after a moment: look again at what is true NOW before removing anything.
                // A phone whose owner switched notifications on in the meantime wants this token.
                val removable = synchronized(lock) {
                    val p = prefs(ctx)
                    val ok = FcmPolicy.legacyTokenRemovable(isEnabled(ctx), p.getString(TOKEN_KEY, null) != null)
                    p.edit().putBoolean(LEGACY_DONE_KEY, true).apply()   // settled either way: it ran
                    if (ok && !token.isNullOrEmpty()) {
                        p.edit().putStringSet(PENDING_KEY, FcmPolicy.queueRemoval(p.getStringSet(PENDING_KEY, emptySet())!!.toSet(), token)).apply()
                    }
                    ok
                }
                if (!removable) return@addOnSuccessListener
                if (!token.isNullOrEmpty()) flushRemovals(ctx)
                disable(ctx)
            }
        }
    }

    /** Opt-out: drop the token so Google forgets this install (the relay's copy is removed by [removeRegistration]). */
    private fun disable(ctx: Context) {
        runCatching {
            if (FirebaseApp.getApps(ctx).isNotEmpty()) {
                val fm = FirebaseMessaging.getInstance()
                fm.isAutoInitEnabled = false
                fm.deleteToken()
            }
        }
    }
}

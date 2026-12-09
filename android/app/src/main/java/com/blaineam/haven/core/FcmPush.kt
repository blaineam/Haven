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
    }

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
        val pending = synchronized(lock) { prefs(ctx).getStringSet(PENDING_KEY, emptySet())!!.toSet() }
        for (t in pending) HavenNet.unregisterAndroidPushToken(t) { settled ->
            if (settled) synchronized(lock) {
                val p = prefs(ctx)
                p.edit().putStringSet(PENDING_KEY, p.getStringSet(PENDING_KEY, emptySet())!!.toSet() - t).apply()
            }
        }
    }

    /** On return to the foreground: renew a week-old registration, and notice a revoked permission. */
    fun syncIfDue(ctx: Context) {
        val p = prefs(ctx)
        val registered = p.getString(TOKEN_KEY, null) != null
        val due = FcmPolicy.renewalDue(p.getLong(AT_KEY, 0L), System.currentTimeMillis())
        if (registered && (due || !notificationsAllowed(ctx)) || (isEnabled(ctx) && due)) sync(ctx)
        else flushRemovals(ctx)
    }

    /** Idempotent: (re)initialise Firebase and register the current token when opted in. Safe to call
     *  on every launch; does nothing (and touches no Firebase class) when it should not run. If a
     *  registration exists but should not (switch off, permission revoked), it is removed instead. */
    fun sync(ctx: Context) {
        if (HavenOffline.enabled) return
        flushRemovals(ctx)
        val hasRegistration = prefs(ctx).getString(TOKEN_KEY, null) != null
        when (FcmPolicy.decide(isEnabled(ctx), configured(), playServices(ctx), notificationsAllowed(ctx), hasRegistration)) {
            FcmPolicy.Decision.NOTHING -> return
            FcmPolicy.Decision.UNREGISTER -> { removeRegistration(ctx); disable(ctx); return }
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

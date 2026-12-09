package com.blaineam.haven.core

/**
 * The pure rules of the optional FCM wake-up, kept free of Firebase so they are unit-tested.
 *
 * The push is a CONTENT-FREE doorbell: the worker sends `w=1` (and `c=1` for a call) and nothing else;
 * the app then pulls and decrypts the real message from its relay. Google sees timing and the device
 * token — the same as Apple sees for APNs — and never a byte of content.
 */
object FcmPolicy {
    const val PREF = "haven.fcm"
    const val KEY = "enabled"

    /** What the registration signature covers. The prefix keeps this message space disjoint from an
     *  APNs registration and from a /flag, so none of those signatures can be replayed as this one. */
    fun registrationMaterial(token: String) = "fcm-v1:$token"

    /** Firebase is initialised only when the user opted in, the build carries the owner's Firebase
     *  values, and Google Play services exist on the phone (no-op on GrapheneOS / de-Googled ROMs). */
    fun shouldRun(optedIn: Boolean, configured: Boolean, playServices: Boolean) =
        optedIn && configured && playServices

    fun configured(projectId: String, appId: String, apiKey: String, senderId: String) =
        projectId.isNotBlank() && appId.isNotBlank() && apiKey.isNotBlank() && senderId.isNotBlank()

    fun isWake(data: Map<String, String>) = data["w"] == "1"
    fun isCall(data: Map<String, String>) = data["c"] == "1"

    // ---- When this device registers with, renews at, and removes itself from the push relay ----
    //
    // The privacy page says registrations are removed when you turn notifications off. These rules are
    // what makes that true: turning the switch off, the OS notification permission being revoked, and an
    // erased identity all end in `/unregister`, and one that cannot be sent is kept and retried.

    /** What the relay's `/unregister` signature covers. A fixed prefix keeps it disjoint from a registration. */
    fun unregisterMaterial(token: String) = "unregister-v1:$token"

    enum class Decision { REGISTER, UNREGISTER, NOTHING }

    /**
     * REGISTER when the user opted in, the build and phone can do FCM, and the OS lets us notify.
     * UNREGISTER when a registration exists but any of that stopped being true (switch off, permission
     * revoked, Google services gone) — it never depends on Firebase being usable, only on having a token to remove.
     */
    fun decide(optedIn: Boolean, configured: Boolean, playServices: Boolean,
               notificationsAllowed: Boolean, hasRegistration: Boolean): Decision = when {
        optedIn && configured && playServices && notificationsAllowed -> Decision.REGISTER
        hasRegistration -> Decision.UNREGISTER
        else -> Decision.NOTHING
    }

    /** A launch registers anyway; a process that stays alive for days renews on return to the foreground. */
    const val RENEW_INTERVAL_MS = 7L * 24 * 3600 * 1000

    fun renewalDue(lastRegisteredAtMs: Long, nowMs: Long, intervalMs: Long = RENEW_INTERVAL_MS): Boolean =
        lastRegisteredAtMs <= 0L || nowMs - lastRegisteredAtMs >= intervalMs || lastRegisteredAtMs > nowMs + intervalMs

    /** Queue a token whose removal is owed to the relay. */
    fun queueRemoval(pending: Set<String>, token: String): Set<String> =
        if (token.isBlank()) pending else pending + token

    /** A token that registers again is wanted again: its queued removal must not undo that. */
    fun cancelRemoval(pending: Set<String>, registered: String): Set<String> = pending - registered

    /** A removal is finished on 200, or on a 4xx that retrying cannot fix; offline, 5xx and 429 keep it queued. */
    fun isSettled(status: Int?): Boolean = status != null && (status == 200 || (status in 400..499 && status != 429 && status != 408))
}

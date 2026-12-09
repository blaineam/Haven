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

    /** A removal is finished only on an explicit success (200, which the relay also answers for a token it no
     *  longer holds). A 404 or 401 can be a deploy in progress or a proxy, not "gone"; those, 429, 5xx and
     *  offline all stay queued and are retried with backoff. */
    fun isSettled(status: Int?): Boolean = status == 200

    /** A removal is given up after this many unsettled sends; the relay's own expiry then removes the row. */
    const val MAX_ATTEMPTS = 12

    /** Wait before the next send: 1 minute, doubling, capped at 12 hours. */
    fun retryDelayMs(attempts: Int): Long =
        if (attempts <= 0) 0L else minOf(60_000L shl minOf(attempts - 1, 12), 12L * 3600 * 1000)

    fun sendDue(attempts: Int, lastTryMs: Long, nowMs: Long): Boolean =
        attempts < MAX_ATTEMPTS && (lastTryMs > nowMs || nowMs - lastTryMs >= retryDelayMs(attempts))

    /** Foreground with notifications on: register again when nothing is stored, when a removal was pending
     *  (the user turned notifications off and back on), or when the weekly renewal is due. */
    fun reRegistrationDue(hasToken: Boolean, hadPendingRemoval: Boolean, lastRegisteredAtMs: Long, nowMs: Long): Boolean =
        !hasToken || hadPendingRemoval || renewalDue(lastRegisteredAtMs, nowMs)

    /** Notifications were switched off before this version stored a token: the owner once set the switch,
     *  it is off now, and no token is stored. The current token (if Google still gives one) is removed once. */
    fun legacyCleanupNeeded(everSet: Boolean, optedIn: Boolean, hasRegistration: Boolean, done: Boolean): Boolean =
        everSet && !optedIn && !hasRegistration && !done

    /** The token Google hands over for the legacy cleanup may be removed only if nothing has changed since
     *  it was asked for: notifications are still off and this phone has not registered a token of its own
     *  meanwhile. If the owner switched them on during the seconds Google took to answer, the token is
     *  wanted: leave it alone (and do not delete it from Google). */
    fun legacyTokenRemovable(optedInNow: Boolean, hasRegistrationNow: Boolean): Boolean =
        !optedInNow && !hasRegistrationNow
}

package com.blaineam.haven.core

/**
 * Rules for the relay's time-limited TURN credentials. The relay publishes `turnUser` as
 * `<expiry unix seconds>:<label>` with a password derived from it, and refuses anything else once the
 * expiry has passed. Mirrors the core's `credential_expiry` / `credentials_usable`
 * (core/haven-net/src/turn.rs) and the Apple client.
 */
object TurnCredentialPolicy {
    /** Refresh when less than this is left (seconds): a call may run longer than a few minutes. */
    const val MARGIN_SECS = 600L

    /** The expiry a REST username carries, or null for any other shape (including the retired static `haven`). */
    fun expiry(user: String): Long? {
        val i = user.indexOf(':')
        if (i < 0) return null
        val exp = user.substring(0, i)
        val label = user.substring(i + 1)
        if (label.isEmpty() || label.length > 64 || !label.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' }) return null
        if (exp.isEmpty() || exp.length > 12 || !exp.all { it in '0'..'9' }) return null
        return exp.toLongOrNull()
    }

    /** Good for at least [marginSecs] more seconds. */
    fun usable(user: String, nowSecs: Long, marginSecs: Long = MARGIN_SECS): Boolean =
        expiry(user)?.let { it > nowSecs + marginSecs } ?: false

    /** Fetch the relay's current interface before a call when this is true. */
    fun needsRefresh(user: String?, nowSecs: Long): Boolean = !usable(user.orEmpty(), nowSecs)

    /** May these credentials go to ICE at all? Never past their expiry; a name that is not the REST shape
     *  (an older relay that still serves the static pair) is passed through as before. */
    fun mayUse(user: String, nowSecs: Long): Boolean = expiry(user)?.let { it > nowSecs } ?: true

    fun nowSecs(): Long = System.currentTimeMillis() / 1000
}

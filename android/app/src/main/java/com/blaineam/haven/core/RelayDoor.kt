package com.blaineam.haven.core

/**
 * When is a relay's address left alone, and for how long?
 *
 * One request without an answer used to close the address for two minutes, for everything: posts,
 * photos, uploads. On a weak signal one request in a while does fail, so a phone could spend most of
 * its time not asking. Now the first failure costs seconds and only a relay that keeps failing is
 * left alone for longer. An address that answered something else moments ago is not gone at all: that
 * one file hung, or the signal dipped, and it takes several such failures to close it.
 */
internal object RelayDoor {
    private val COOLDOWNS_MS = longArrayOf(5_000L, 15_000L, 45_000L, 120_000L)
    /** An address that answered this recently is there. */
    const val ANSWERED_RECENTLY_MS = 20_000L
    /** ...unless this many requests in a row have failed since. */
    const val FAILURES_DESPITE_ANSWERS = 4
    /** A relay that answered this recently, and has not failed since, is asked for a file before the others. */
    const val PROVEN_MS = 120_000L
    /** How long a relay that has not is waited for before another is asked for the file: it can take the
     *  connection and then say nothing. It is not given up: when nobody else has the file it gets its full time. */
    const val QUIET_MS = 3_000L
    /** ...and when one of the others is known to be answering. */
    const val QUIET_BESIDE_PROVEN_MS = 1_500L

    /** How long the [fails]-th failure in a row closes the address (1 = the first). */
    fun cooldownMs(fails: Int): Long = COOLDOWNS_MS[(fails - 1).coerceIn(0, COOLDOWNS_MS.size - 1)]

    /** One address' record. Not thread-safe: the caller holds a lock. */
    class Record {
        var fails = 0; private set
        private var since = 0
        private var answeredAt = Long.MIN_VALUE / 2

        fun answered(nowMs: Long) { answeredAt = nowMs; fails = 0; since = 0 }

        /** It answered moments ago and nothing has failed since. */
        fun proven(nowMs: Long): Boolean = since == 0 && nowMs - answeredAt < PROVEN_MS

        /** Until when the address is closed after this failure, or null to keep using it. */
        fun failed(nowMs: Long): Long? {
            since++
            if (nowMs - answeredAt < ANSWERED_RECENTLY_MS && since < FAILURES_DESPITE_ANSWERS) return null
            since = 0
            fails++
            return nowMs + cooldownMs(fails)
        }
    }

    /**
     * Is a request worth making once more, and after how long? 401: the relay could not verify the
     * signature. Each one is good for one use, so the network repeating a request on a new connection
     * is refused although nothing is wrong; a fresh signature settles it. 429 and 503: it is busy and says so.
     */
    fun retryAfterMs(e: Throwable?): Long? = when {
        e is HavenNet.RelayForbidden && e.code == 401 -> 0L
        e is RelayBusy -> e.waitMs
        else -> null
    }

    const val BUSY_WAIT_MS = 1_000L
    const val BUSY_WAIT_MAX_MS = 5_000L
    fun busyWaitMs(retryAfter: String?): Long =
        ((retryAfter?.trim()?.toLongOrNull() ?: 1L) * 1_000L).coerceIn(BUSY_WAIT_MS, BUSY_WAIT_MAX_MS)
}

/** The relay answered "later" (429, 503): it is there, it just can't take this now. */
internal class RelayBusy(code: Int, val waitMs: Long) : java.io.IOException("http $code")

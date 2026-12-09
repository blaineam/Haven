package com.blaineam.haven.core

/**
 * The legacy request-signature setting of a relay this phone hosts, decided before it serves. Pure
 * rules, so they are unit-tested; [HavenNet] reads and writes the stored values and calls the core.
 */
object HostedRelayLegacyAuth {
    const val EXPLICIT_KEY = "hostedRelayLegacyAuth"
    const val INSTALLED_KEY = "installFirstRunMs"

    /** An install that already held an account when this record was first made predates it (`0`, so the
     *  dated default keeps the legacy form ON for it); a new one is stamped with [nowMs]. A stored value never moves. */
    fun installedMs(stored: Long?, hasAccount: Boolean, nowMs: Long): Long =
        stored ?: if (hasAccount) 0L else nowMs
}

package com.blaineam.haven.core

import android.content.Context
import java.io.File

/**
 * The legacy request-signature setting of a relay this phone hosts, decided before it serves. Pure
 * rules, so they are unit-tested; [HavenNet] reads and writes the stored values and calls the core.
 */
object HostedRelayLegacyAuth {
    const val EXPLICIT_KEY = "hostedRelayLegacyAuth"

    /** When this install first ran. A value already recorded never moves. Otherwise an install that
     *  already held Haven's own state when the record was first made predates it (`0`, so the dated
     *  default keeps the legacy form ON for it) and a new one is stamped with [nowMs]. */
    fun installedMs(stored: Long?, hadPriorState: Boolean, nowMs: Long): Long =
        stored ?: if (hadPriorState) 0L else nowMs
}

/**
 * The install date behind the dated default (off for an install first run on or after 2027-03-01).
 *
 * It is recorded by [com.blaineam.haven.HavenApplication] at the very first run, before any account
 * exists and before Haven writes any state of its own, so a new install is stamped with the real date.
 * It lives in its own preferences file (`haven.install`), which no backup carries (the backup rules
 * allow only `files/backup/`, and exclude shared preferences on Android 11 and older): a restore
 * onto another phone starts the record afresh, which is right because identities do not travel in a
 * backup either. An install that already had state of its own (any `haven.*` preferences file) when
 * this build first ran is recorded as `0`, so its relay keeps the older signature on. An identity
 * erase wipes the file with everything else; the next run records a new install, which is what an
 * erased identity is.
 */
object InstallRecord {
    const val PREFS = "haven.install"
    const val KEY = "firstRunMs"

    /** True when [prefsFileNames] (the `shared_prefs` directory listing) hold Haven's own state from before. */
    fun hadPriorState(prefsFileNames: List<String>): Boolean =
        prefsFileNames.any { it.startsWith("haven.") && it != "$PREFS.xml" }

    /** Record the install date if it has not been recorded, and return it. Idempotent. */
    fun ensure(context: Context, nowMs: Long = System.currentTimeMillis()): Long {
        val app = context.applicationContext
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (p.contains(KEY)) return p.getLong(KEY, 0L)
        val names = File(app.applicationInfo.dataDir, "shared_prefs").list()?.toList().orEmpty()
        val v = HostedRelayLegacyAuth.installedMs(null, hadPriorState(names), nowMs)
        p.edit().putLong(KEY, v).commit()
        return v
    }

    /** The recorded date (`ensure` must have run); `0` (legacy on) if it somehow has not. */
    fun recorded(context: Context): Long =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getLong(KEY, 0L)
}

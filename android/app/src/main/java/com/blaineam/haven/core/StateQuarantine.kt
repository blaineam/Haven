package com.blaineam.haven.core

import java.io.File

/**
 * Sealed engine state that no key can open (the data came back from a restore or device transfer, the
 * Keystore-wrapped key did not). Rather than leave the app unable to write anything, the files are
 * renamed to `<name>.unreadable-<time>` (kept on disk, never deleted) so the app can mint a key and
 * start again from the account and re-sync from relays and the user's other devices.
 */
object StateQuarantine {
    private const val PREFIX = "haven_social_state_"

    /** Rename every sealed state file in [dir] aside. True when no sealed state file remains. */
    fun moveAside(dir: File, nowMs: Long): Boolean {
        val sealed = dir.listFiles()?.filter { it.name.startsWith(PREFIX) && it.name.endsWith(".sealed") } ?: return false
        for (f in sealed) {
            val target = File(dir, f.name.removeSuffix(".sealed") + ".unreadable-$nowMs")
            if (!f.renameTo(target)) return false
        }
        return dir.listFiles()?.none { it.name.startsWith(PREFIX) && it.name.endsWith(".sealed") } == true
    }
}

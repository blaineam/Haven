package com.blaineam.haven.core

import java.io.File
import java.io.FileOutputStream

/**
 * Crash-safe, re-probing identity erase (the recovery screen and Settings "Start over").
 *
 * The danger it closes: an erase that dies half-way (process kill, ANR, power loss, a failed delete) must
 * never leave a state that looks "valid and empty" next to existing app data — that would let `HavenCore`
 * mint a NEW identity and attach the old contacts, relays, push token and media to it. So:
 *  * an fsynced marker is written BEFORE anything is destroyed (file and parent directory);
 *  * phase 1 (this process) erases the identity — Keystore keys first, then the stores, aborting before the
 *    stores if a key survives — and restarts at once;
 *  * phase 2 runs in the FRESH process, before anything else opens: erase again (idempotent), wipe all app
 *    data, VERIFY it is empty, and only then delete the marker. A failed check keeps the marker and blocks;
 *  * [IdentityProbe] and `HavenCore.loadOrCreate` refuse to mint over an onboarded app.
 * A resume only ever continues an erase the user already confirmed; nothing here erases on its own.
 */
object IdentityErase {
    const val MARKER = "erase_pending"

    /**
     * Names a LIBRARY (not Haven) may legitimately recreate right after a wipe, in `filesDir`, `databases` or
     * `no_backup`: androidx.profileinstaller (`profileInstalled`, `profileinstaller_profileWrittenFor_…`), WorkManager's
     * database, Firebase / Google Play services files. Haven itself keeps nothing outside `shared_prefs`, `filesDir`
     * and the cache (no external dirs, no `getDir`, no databases of its own).
     */
    private val LIBRARY_PREFIXES = listOf("profileinstall", "androidx.", "google_", "com.google", "firebase", "datastore", "persistedinstallation", "generatefid")
    private fun libraryOwned(name: String): Boolean = name.lowercase().let { n -> LIBRARY_PREFIXES.any { n.startsWith(it) } }

    enum class Outcome { ERASED, FAILED, OPENABLE }

    fun markerFile(dir: File) = File(dir, MARKER)
    fun pending(dir: File): Boolean = markerFile(dir).exists()

    /** Write the marker and force it (and its directory entry) to disk before the caller destroys anything. */
    fun begin(dir: File) {
        dir.mkdirs()
        FileOutputStream(markerFile(dir)).use { it.write(1); it.flush(); it.fd.sync() }
        syncDir(dir)
    }

    /** Delete the marker and force the deletion durable: a non-durable delete could resurrect it after a power cut. */
    fun finish(dir: File) {
        markerFile(dir).delete()
        syncDir(dir)
        // A marker that cannot be removed would make every launch wipe, halt and relaunch forever without ever
        // reaching the recovery screen: fail loudly so the resume reports it and the app stays up, blocked.
        if (markerFile(dir).exists()) throw java.io.IOException("erase marker could not be removed")
    }

    private fun syncDir(dir: File) {
        runCatching {
            val fd = android.system.Os.open(dir.path, android.system.OsConstants.O_RDONLY, 0)
            try { android.system.Os.fsync(fd) } finally { android.system.Os.close(fd) }
        }
    }

    /**
     * True when no Haven-owned state is left: no `haven.*` preference file and nothing in `filesDir` beyond what
     * a library recreates on its own. (Library prefs such as Firebase's are not Haven data and are ignored.)
     */
    fun verifiedEmpty(
        prefsNames: List<String>,
        filesDirNames: List<String>,
        databaseNames: List<String> = emptyList(),
        noBackupNames: List<String> = emptyList(),
    ): Boolean = offenders(prefsNames, filesDirNames, databaseNames, noBackupNames).values.all { it == 0 }

    /** How many names in each location are NOT allowed after a wipe. Counts only — never the names or their contents. */
    fun offenders(
        prefsNames: List<String>,
        filesDirNames: List<String>,
        databaseNames: List<String> = emptyList(),
        noBackupNames: List<String> = emptyList(),
    ): Map<String, Int> = linkedMapOf(
        "prefs" to prefsNames.count { it.startsWith("haven.") },
        "files" to filesDirNames.count { !libraryOwned(it) },
        "databases" to databaseNames.count { !libraryOwned(it) },
        "noBackup" to noBackupNames.count { it != MARKER && !libraryOwned(it) },
    )

    /**
     * Finish an interrupted erase in a fresh process. Exceptions propagate and the marker stays (the caller
     * blocks); the marker is deleted only after [verify] says the wipe is complete. True when it resumed one.
     */
    fun resume(dir: File, eraseIdentity: () -> Unit, wipeStorage: () -> Unit, verify: () -> Boolean): Boolean {
        if (!pending(dir)) return false
        eraseIdentity()
        wipeStorage()
        if (!verify()) throw IllegalStateException("erase wipe incomplete; leaving the marker so it is retried")
        finish(dir)
        return true
    }

    /**
     * Marker -> identity erase -> light best-effort resets -> restart. The heavy storage wipe and the marker's
     * deletion happen in the fresh process ([resume]). False when the identity erase failed: the marker is
     * cleared again (every partial state of [IdentityPrefsMigration.eraseWith] is a blocked one) and nothing
     * restarts.
     */
    fun run(dir: File, eraseIdentity: () -> Unit, wipeRest: () -> Unit, restart: () -> Unit): Boolean {
        val hadMarker = pending(dir)   // a pre-existing marker belongs to an earlier, confirmed erase: never delete it here
        try {
            begin(dir)
            eraseIdentity()
        } catch (e: Throwable) {
            android.util.Log.e("IdentityErase", "identity erase failed (${e.javaClass.simpleName}); leaving the app running")
            if (!hadMarker) runCatching { finish(dir) }
            return false
        }
        runCatching { wipeRest() }
        restart()
        return true
    }

    /**
     * What the confirmed Erase button runs: re-probe first (a transient Keystore failure may have passed), and
     * only destroy anything when the store STILL cannot be opened after [attempts] tries.
     */
    fun guarded(
        probe: () -> Unit,
        attempts: Int = 3,
        pauseMs: Long = 500,
        sleep: (Long) -> Unit = { Thread.sleep(it) },
        erase: () -> Boolean,
    ): Outcome {
        repeat(attempts) { i ->
            if (runCatching(probe).isSuccess) return Outcome.OPENABLE
            if (i < attempts - 1) sleep(pauseMs)
        }
        return if (erase()) Outcome.ERASED else Outcome.FAILED
    }
}

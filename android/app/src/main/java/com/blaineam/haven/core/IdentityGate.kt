package com.blaineam.haven.core

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.compose.runtime.mutableStateOf
import java.io.File

/**
 * The single gate for the identity store, for EVERY entry point: [MainActivity] asks it first, and
 * `HavenNet.init` (workers, the car, the Assistant, FCM wakes) goes through the memoized [ensureOpen], so
 * `blocked` is real for background starts too. When the saved identity cannot be unlocked (a failed legacy
 * migration, a lost Keystore key over existing data, a legacy/new mismatch, a damaged seed or seedless grant)
 * the app shows the recovery screen instead of crashing and no engine boots.
 *
 * Nothing here ever erases anything by itself: [eraseAndRestart] runs only from the recovery screen's
 * confirmed button, and a resume only finishes an erase the user already confirmed (an `erase_pending` marker).
 * One process-wide lock plus the `erasing` flag keep an erase, a resume and an open from overlapping.
 * Failures log only the exception CLASS — never a message or any identity data.
 */
object IdentityGate {
    private val lock = Any()
    private val ui = Handler(Looper.getMainLooper())

    @Volatile var blocked: Boolean = false
        private set
    @Volatile private var verified = false
    @Volatile private var erasingFlag = false

    /** True while an erase or a resume is running (recomposes the recovery screen). */
    val erasing: Boolean get() = erasingFlag
    val erasingState = mutableStateOf(false)
    /** The last erase/resume failed; survives an activity recreation. */
    val eraseFailedState = mutableStateOf(false)

    internal fun tryBeginErase(): Boolean = synchronized(lock) {
        if (erasingFlag) false else { erasingFlag = true; erasingState.value = true; true }
    }
    internal fun endErase() { erasingFlag = false; erasingState.value = false }

    fun markBlocked() { blocked = true; verified = false }

    private fun listPrefs(app: Context): List<String> =
        File(app.dataDir, "shared_prefs").listFiles().orEmpty().map { it.name }.filter { it.endsWith(".xml") }.map { it.removeSuffix(".xml") }

    /** Finish an interrupted, already-confirmed erase (heavy: call off the main thread). Throws if it cannot finish. */
    internal fun resumePending(context: Context): Boolean {
        val app = context.applicationContext
        return IdentityErase.resume(
            dir = app.noBackupFilesDir,
            eraseIdentity = { IdentityPrefsMigration.eraseAll(app) },
            wipeStorage = { wipeAppStorage(app) },
            verify = { IdentityErase.verifiedEmpty(listPrefs(app), app.filesDir.list().orEmpty().toList()) },
        )
    }

    /**
     * Called first thing from `Application.onCreate`: if an erase was interrupted, finish it on a background
     * thread (the wipe can be large) and relaunch, while the gate reports "erasing". True when one is pending —
     * the caller must then skip every other initialisation in this process.
     */
    fun beginResumeIfPending(context: Context): Boolean {
        val app = context.applicationContext
        if (!IdentityErase.pending(app.noBackupFilesDir)) return false
        if (!tryBeginErase()) return true
        blocked = true
        Thread({
            try {
                synchronized(lock) { resumePending(app) }
                restartApp(app, halt = true)   // already-open handles (WorkManager, Firebase) must not outlive the wipe
            } catch (e: Throwable) {
                Log.e("IdentityGate", "interrupted erase could not finish (${e.javaClass.simpleName})")
                eraseFailedState.value = true
                markBlocked()
            } finally { endErase() }
        }, "haven-erase-resume").start()
        return true
    }

    /** True when the identity store opened and its saved identity is readable. */
    fun open(
        context: Context,
        resume: () -> Unit = { resumePending(context) },
        probe: () -> Unit = { HavenCore.probeIdentityStore(context) },
    ): Boolean {
        if (erasingFlag) { blocked = true; return false }
        return synchronized(lock) {
            if (erasingFlag) { blocked = true; return@synchronized false }
            try {
                resume()
                probe()
                blocked = false
                verified = true
                true
            } catch (e: Throwable) {
                markBlocked()
                Log.e("IdentityGate", "identity store could not be unlocked (${e.javaClass.simpleName})")
                false
            }
        }
    }

    /** Memoized [open] for background entry points: true once the store has been proven readable in this process. */
    fun ensureOpen(context: Context): Boolean {
        if (verified) return true
        if (blocked || erasingFlag) return false
        return open(context)
    }

    /**
     * The destructive path, run OFF the main thread. It re-probes first (a transient Keystore failure may have
     * cleared since the screen appeared, in which case nothing is erased); the heavy storage wipe happens in the
     * fresh process after the restart. [onDone] runs on the main thread (not at all after a successful erase).
     */
    fun eraseAndRestart(context: Context, onDone: (IdentityErase.Outcome) -> Unit) {
        val app = context.applicationContext
        if (!tryBeginErase()) return              // already erasing: the UI shows it
        eraseFailedState.value = false
        Thread({
            var outcome = IdentityErase.Outcome.FAILED
            try {
                outcome = synchronized(lock) {
                    IdentityErase.guarded(
                        probe = { HavenCore.probeIdentityStore(app) },
                        erase = {
                            IdentityErase.run(
                                dir = app.noBackupFilesDir,
                                eraseIdentity = { IdentityPrefsMigration.eraseAll(app) },
                                wipeRest = { wipeAllButIdentity(app) },
                                restart = { restartApp(app, halt = true) },
                            )
                        },
                    )
                }
            } finally {
                if (outcome == IdentityErase.Outcome.OPENABLE) { blocked = false; verified = true }
                if (outcome == IdentityErase.Outcome.FAILED) eraseFailedState.value = true
                endErase()
            }
            ui.post { onDone(outcome) }
        }, "haven-identity-erase").start()
    }
}

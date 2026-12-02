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
 * `blocked` is real outside the activity too. When the saved identity cannot be unlocked (a failed legacy
 * migration, a lost Keystore key over existing data, a legacy/new mismatch, a damaged seed or seedless grant)
 * the app shows the recovery screen instead of crashing and no engine boots.
 *
 * Nothing here ever erases anything by itself: [eraseAndRestart] runs only from the recovery screen's
 * confirmed button, and a resume only finishes an erase the user already confirmed (an `erase_pending` marker).
 * While a marker is pending the gate is NEVER open: the only way forward is the background resume + relaunch
 * (never an inline wipe, never the "store opens fine" shortcut). One process-wide lock plus the `erasing` flag
 * keep an erase, a resume and an open from overlapping. Failures log only the exception CLASS.
 */
object IdentityGate {
    private val lock = Any()
    private val ui = Handler(Looper.getMainLooper())

    @Volatile var blocked: Boolean = false
        private set
    @Volatile private var verified = false
    @Volatile private var erasingFlag = false
    @Volatile private var lastRetryAt = 0L

    /** True while an erase or a resume is running (recomposes the recovery screen). */
    val erasing: Boolean get() = erasingFlag
    val erasingState = mutableStateOf(false)
    /** The last erase/resume failed; survives an activity recreation. */
    val eraseFailedState = mutableStateOf(false)

    internal val isVerified: Boolean get() = verified

    internal fun tryBeginErase(): Boolean = synchronized(lock) {
        if (erasingFlag) false else { erasingFlag = true; erasingState.value = true; true }
    }
    internal fun endErase() { erasingFlag = false; erasingState.value = false }

    fun markBlocked() { blocked = true; verified = false }

    private fun markerPending(app: Context) = IdentityErase.pending(app.applicationContext.noBackupFilesDir)

    private fun names(dir: File?): List<String> = dir?.list().orEmpty().toList()

    /** Finish an interrupted, already-confirmed erase (heavy: only ever on a background thread). Throws if it cannot finish. */
    internal fun resumePending(context: Context): Boolean {
        val app = context.applicationContext
        return IdentityErase.resume(
            dir = app.noBackupFilesDir,
            eraseIdentity = { IdentityPrefsMigration.eraseAll(app) },
            wipeStorage = { wipeAppStorage(app) },
            verify = {
                val left = IdentityErase.offenders(
                    prefsNames = names(File(app.dataDir, "shared_prefs")).filter { it.endsWith(".xml") }.map { it.removeSuffix(".xml") },
                    filesDirNames = names(app.filesDir),
                    databaseNames = names(File(app.dataDir, "databases")),
                    noBackupNames = names(app.noBackupFilesDir),
                )
                val ok = left.values.all { it == 0 }
                // Counts per location only: never a file name or any contents.
                if (!ok) Log.e("IdentityGate", "wipe verification failed: " + left.entries.filter { it.value > 0 }.joinToString { "${it.key}=${it.value}" })
                ok
            },
        )
    }

    /** Blocking resume + relaunch for a thread that already holds the erasing flag. Never returns normally on success (the process ends). */
    private fun resumeAndRestart(app: Context): Boolean = try {
        synchronized(lock) { resumePending(app) }
        restartApp(app, halt = true)   // already-open handles (WorkManager, Firebase) must not outlive the wipe
        true
    } catch (e: Throwable) {
        Log.e("IdentityGate", "interrupted erase could not finish (${e.javaClass.simpleName})")
        eraseFailedState.value = true
        markBlocked()
        false
    }

    /** Start the background resume; no-op if one (or an erase) is already running. */
    private fun startResumeThread(app: Context) {
        if (!tryBeginErase()) return
        blocked = true
        eraseFailedState.value = false
        Thread({ try { resumeAndRestart(app) } finally { endErase() } }, "haven-erase-resume").start()
    }

    /** Pure decision for [beginResumeIfPending] (unit-tested): a pending marker starts the resume; the caller then skips all other init. */
    internal fun beginResume(pending: Boolean, start: () -> Unit): Boolean { if (pending) start(); return pending }

    /**
     * Called first thing from `Application.onCreate`: if an erase was interrupted, finish it on a background thread
     * (the wipe can be large) and relaunch. True when one is pending — the caller must then skip every other
     * initialisation in this process (the stores would recreate files mid-wipe).
     */
    fun beginResumeIfPending(context: Context): Boolean {
        val app = context.applicationContext
        return beginResume(markerPending(app)) { startResumeThread(app) }
    }

    /** True when the identity store opened and its saved identity is readable. Never wipes anything inline. */
    fun open(
        context: Context,
        markerPending: () -> Boolean = { markerPending(context) },
        startResume: () -> Unit = { startResumeThread(context.applicationContext) },
        probe: () -> Unit = { HavenCore.probeIdentityStore(context) },
    ): Boolean {
        if (erasingFlag) { blocked = true; return false }
        return synchronized(lock) {
            if (erasingFlag) { blocked = true; return@synchronized false }
            if (markerPending()) {
                // An interrupted erase is waiting: finish it OFF this thread and relaunch. Opening (or probing) now
                // would see "no seed, not onboarded" and let a new identity grow beside the old data.
                markBlocked()
                startResume()
                return@synchronized false
            }
            try {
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

    /**
     * Memoized, retrying [open] for background entry points (pure over [now] and [pending] so it is unit-tested):
     * true once proven readable; false while erasing or while a marker is pending; after a failure it retries at
     * most every [RETRY_MS] (a transient Keystore failure before first unlock must not stall sync for the whole
     * process lifetime).
     */
    internal fun ensure(now: Long, pending: Boolean, openNow: () -> Boolean): Boolean {
        if (erasingFlag) return false
        if (verified) return true
        if (pending) return false
        if (blocked) {
            if (now - lastRetryAt < RETRY_MS) return false
        }
        lastRetryAt = now
        return openNow()
    }

    fun ensureOpen(context: Context): Boolean =
        ensure(android.os.SystemClock.elapsedRealtime(), markerPending(context)) { open(context) }

    /** Applies the outcome of a confirmed erase. An openable store only reopens the gate when NO marker is pending. */
    internal fun applyOutcome(outcome: IdentityErase.Outcome, markerPending: Boolean) {
        if (outcome == IdentityErase.Outcome.OPENABLE && !markerPending) { blocked = false; verified = true }
        if (outcome == IdentityErase.Outcome.FAILED) eraseFailedState.value = true
    }

    /**
     * The confirmed Erase decision: with a marker pending it ONLY resumes (never the probe shortcut); otherwise it
     * re-probes first and erases only when the store still cannot be opened.
     */
    internal fun eraseFlow(
        markerPending: () -> Boolean,
        resumeNow: () -> Boolean,
        probe: () -> Unit,
        erase: () -> Boolean,
        sleep: (Long) -> Unit = { Thread.sleep(it) },
    ): IdentityErase.Outcome {
        if (markerPending()) return if (resumeNow()) IdentityErase.Outcome.ERASED else IdentityErase.Outcome.FAILED
        return IdentityErase.guarded(probe = probe, sleep = sleep, erase = erase)
    }

    /**
     * The destructive path, run OFF the main thread. The heavy storage wipe happens in the fresh process after the
     * restart. [onDone] runs on the main thread (not at all after a successful erase: the process ends).
     */
    fun eraseAndRestart(context: Context, onDone: (IdentityErase.Outcome) -> Unit) {
        val app = context.applicationContext
        if (!tryBeginErase()) return              // already erasing: the UI shows it
        eraseFailedState.value = false
        Thread({
            var outcome = IdentityErase.Outcome.FAILED
            try {
                outcome = eraseFlow(
                    markerPending = { markerPending(app) },
                    resumeNow = { resumeAndRestart(app) },
                    probe = { synchronized(lock) { HavenCore.probeIdentityStore(app) } },
                    erase = {
                        synchronized(lock) {
                            IdentityErase.run(
                                dir = app.noBackupFilesDir,
                                eraseIdentity = { IdentityPrefsMigration.eraseAll(app) },
                                wipeRest = { wipeAllButIdentity(app) },
                                restart = { restartApp(app, halt = true) },
                            )
                        }
                    },
                )
            } finally {
                applyOutcome(outcome, markerPending(app))
                endErase()
            }
            ui.post { onDone(outcome) }
        }, "haven-identity-erase").start()
    }

    private const val RETRY_MS = 30_000L
}

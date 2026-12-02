package com.blaineam.haven.core

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * The single launch gate for the identity store. [MainActivity] asks it BEFORE anything else touches
 * [HavenCore]; when the saved identity cannot be unlocked (a failed legacy migration, a lost Keystore key
 * over existing data, a legacy/new mismatch, a damaged seed or seedless grant) the app shows the recovery
 * screen instead of crashing.
 *
 * Nothing here ever erases anything by itself: [eraseAndRestart] runs only from the recovery screen's
 * confirmed button, and [resumePending] only finishes an erase the user already confirmed (and that was
 * interrupted). Failures log only the exception CLASS — never a message or any identity data.
 */
object IdentityGate {
    @Volatile var blocked: Boolean = false
        private set

    /** Finish an interrupted, already-confirmed erase. True when one was resumed. Throws if it cannot finish. */
    internal fun resumePending(context: Context): Boolean {
        val app = context.applicationContext
        return IdentityErase.resume(app.noBackupFilesDir, { IdentityPrefsMigration.eraseAll(app) }, { wipeAppStorage(app) })
    }

    /** True when the identity store opened and its saved identity is readable. */
    fun open(
        context: Context,
        resume: () -> Unit = { resumePending(context) },
        probe: () -> Unit = { HavenCore.probeIdentityStore(context) },
    ): Boolean {
        return try {
            resume()
            probe()
            blocked = false
            true
        } catch (e: Throwable) {
            blocked = true
            Log.e("IdentityGate", "identity store could not be unlocked (${e.javaClass.simpleName})")
            false
        }
    }

    /**
     * The destructive path, run OFF the main thread (it can take a while with a lot of media). It re-probes
     * first: a transient Keystore failure may have cleared since the screen appeared, in which case nothing is
     * erased. [onDone] runs on the main thread (not at all after a successful erase: the process restarts).
     */
    fun eraseAndRestart(context: Context, onDone: (IdentityErase.Outcome) -> Unit) {
        val app = context.applicationContext
        Thread({
            val outcome = IdentityErase.guarded(
                probe = { HavenCore.probeIdentityStore(app) },
                erase = {
                    IdentityErase.run(
                        dir = app.noBackupFilesDir,
                        eraseIdentity = { IdentityPrefsMigration.eraseAll(app) },
                        wipeRest = { wipeAllButIdentity(app); wipeAppStorage(app) },
                        restart = { restartApp(app, halt = true) },
                    )
                },
            )
            if (outcome == IdentityErase.Outcome.OPENABLE) blocked = false
            Handler(Looper.getMainLooper()).post { onDone(outcome) }
        }, "haven-identity-erase").start()
    }
}

package com.blaineam.haven.core

import java.io.File
import java.io.FileOutputStream

/**
 * Crash-safe, re-probing identity erase (used by the recovery screen and Settings "Start over").
 *
 * The danger it closes: an erase that dies half-way (process kill, ANR, power loss) must never leave a
 * state that looks "valid and empty" next to existing app data — that would let `HavenCore` mint a NEW
 * identity and attach the old contacts, relays, push token and media to it. So:
 *  * an fsynced marker is written BEFORE anything is destroyed and removed only after everything is gone;
 *  * if the marker exists at launch, the interrupted erase is RESUMED before anything touches the identity;
 *  * the Keystore keys are deleted before the store files ([IdentityPrefsMigration.eraseWith]), so every
 *    partial state is "data without a key" (the gate shows again) or fully empty;
 *  * [IdentityProbe] refuses an empty identity over an onboarded app.
 * A resume only ever continues an erase the user already confirmed; nothing here erases on its own.
 */
object IdentityErase {
    const val MARKER = "erase_pending"

    enum class Outcome { ERASED, FAILED, OPENABLE }

    fun markerFile(dir: File) = File(dir, MARKER)
    fun pending(dir: File): Boolean = markerFile(dir).exists()

    /** Write the marker and force it to disk before the caller destroys anything. */
    fun begin(dir: File) {
        dir.mkdirs()
        FileOutputStream(markerFile(dir)).use { it.write(1); it.flush(); it.fd.sync() }
    }

    fun finish(dir: File) { markerFile(dir).delete() }

    /** Finish an interrupted erase. Exceptions propagate (the caller shows the gate again). True when it resumed one. */
    fun resume(dir: File, eraseIdentity: () -> Unit, wipeStorage: () -> Unit): Boolean {
        if (!pending(dir)) return false
        eraseIdentity()
        wipeStorage()
        finish(dir)
        return true
    }

    /**
     * Marker -> identity -> everything else -> marker removed -> restart. False when the identity erase failed
     * (the marker is cleared again: every partial state of [IdentityPrefsMigration.eraseWith] is a blocked one,
     * and the user decides what to do next) — nothing restarts then.
     */
    fun run(dir: File, eraseIdentity: () -> Unit, wipeRest: () -> Unit, restart: () -> Unit): Boolean {
        try {
            begin(dir)
            eraseIdentity()
        } catch (e: Throwable) {
            android.util.Log.e("IdentityErase", "identity erase failed (${e.javaClass.simpleName}); leaving the app running")
            runCatching { finish(dir) }
            return false
        }
        runCatching { wipeRest() }
        finish(dir)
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

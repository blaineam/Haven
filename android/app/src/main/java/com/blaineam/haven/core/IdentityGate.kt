package com.blaineam.haven.core

import android.content.Context
import android.util.Log

/**
 * The single launch gate for the identity store. [MainActivity] asks it BEFORE anything else touches
 * [HavenCore]; when the saved identity cannot be unlocked (a failed legacy migration, a lost Keystore key
 * over existing data, a legacy/new mismatch) the app shows the recovery screen instead of crashing.
 *
 * Nothing here ever erases anything by itself. [eraseAndRestart] runs only from the recovery screen's
 * confirmed button. Failures log only the exception CLASS — never a message or any identity data.
 */
object IdentityGate {
    @Volatile var blocked: Boolean = false
        private set

    /** True when the identity store opened and its saved identity is readable. */
    fun open(context: Context, probe: () -> Unit = { HavenCore.probeIdentityStore(context) }): Boolean {
        return try {
            probe()
            blocked = false
            true
        } catch (e: Exception) {
            blocked = true
            Log.e("IdentityGate", "identity store could not be unlocked (${e.javaClass.simpleName})")
            false
        }
    }

    /** The destructive path: erase the identity stores (failing loudly), then ALL other app data, then restart. */
    fun eraseAndRestart(context: Context): Boolean = startOverWith(
        wipeIdentity = { IdentityPrefsMigration.eraseAll(context) },
        wipeRest = { wipeAllButIdentity(context); wipeAppStorage(context) },
        restart = { restartApp(context) },
    )
}

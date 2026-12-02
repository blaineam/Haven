package com.blaineam.haven.core

import android.content.SharedPreferences
import android.util.Base64

/**
 * What the launch gate proves BEFORE the app runs: the saved identity can actually be read, not merely that
 * the store opens. Pure over the two stores, so it is testable without a device.
 */
object IdentityProbe {
    /**
     * @param identity the master-seed store; @param seedless the seedless-grant store.
     * @param onboarded whether app data says an identity already exists.
     * @param loadSeed builds the account from a decoded seed (catches a corrupt seed).
     * Throws when anything the app needs cannot be read; creates and writes nothing.
     */
    fun check(identity: SharedPreferences, seedless: SharedPreferences, onboarded: Boolean, loadSeed: (ByteArray) -> Unit) {
        if (SeedlessStore.isSeedlessIn(seedless)) {
            SeedlessStore.verifyReadable(seedless)   // every field the engine needs, decrypted
            return
        }
        val stored = identity.getString(HavenCore.KEY_SEED, null)
        if (stored == null) {
            // An empty identity next to an onboarded app is not a fresh install: it is a store that lost its
            // contents. Letting loadOrCreate mint a new seed here would graft the old data onto a stranger.
            if (onboarded) throw IllegalStateException("identity missing over existing app data")
            return
        }
        loadSeed(Base64.decode(stored, Base64.NO_WRAP))
    }
}

package com.blaineam.haven.core

import android.content.SharedPreferences
import java.util.Base64

/**
 * One secret value in an ordinary preferences file, sealed by a [ValueCipher] (the Android Keystore in
 * production), with a legacy plaintext entry it replaces.
 *
 *  * [read] prefers the sealed entry; if that cannot be opened it returns null and NEVER falls back to a
 *    stale plaintext copy (which could be an older key).
 *  * [migrate] seals the plaintext, commits, reads it back and opens it, and only then removes the
 *    plaintext — any failure leaves the plaintext exactly as it was.
 *  * [write] seals; if the Keystore is unavailable AND nothing sealed exists yet, it falls back to the
 *    plaintext entry (the behaviour before sealing) rather than losing the value. It never writes
 *    plaintext next to an existing sealed entry.
 *
 * Values are bytes, stored Base64 (standard, no wrapping — the same alphabet the old entry used).
 */
internal class SealedPrefSlot(
    private val prefs: SharedPreferences,
    private val legacyName: String,
    private val sealedName: String,
    private val cipher: ValueCipher,
) {
    private val tag get() = "slot:$sealedName"

    private fun decode(s: String): ByteArray? = runCatching { Base64.getDecoder().decode(s) }.getOrNull()
    private fun encode(b: ByteArray): String = Base64.getEncoder().encodeToString(b)

    fun read(): ByteArray? {
        prefs.getString(sealedName, null)?.let { sealed ->
            val raw = decode(sealed) ?: return null
            return runCatching { cipher.open(tag, raw) }.getOrNull()
        }
        return prefs.getString(legacyName, null)?.let(::decode)
    }

    fun write(value: ByteArray) {
        val sealed = runCatching { cipher.seal(tag, value) }.getOrNull()
        if (sealed == null) {
            check(!prefs.contains(sealedName)) { "Keystore unavailable; refusing to write plaintext beside a sealed value" }
            prefs.edit().putString(legacyName, encode(value)).commitOrThrow("legacy slot $legacyName")
            return
        }
        prefs.edit().putString(sealedName, encode(sealed)).remove(legacyName).commitOrThrow("sealed slot $sealedName")
    }

    /** True when a plaintext entry was sealed and removed by this call. */
    fun migrate(): Boolean {
        if (prefs.contains(sealedName)) {
            // An interrupted earlier migration: the sealed copy is authoritative once it opens.
            if (prefs.contains(legacyName) && read() != null) prefs.edit().remove(legacyName).commitOrThrow("legacy slot")
            return false
        }
        val plain = prefs.getString(legacyName, null)?.let(::decode) ?: return false
        val sealed = runCatching { cipher.seal(tag, plain) }.getOrNull() ?: return false   // keep the plaintext
        prefs.edit().putString(sealedName, encode(sealed)).commitOrThrow("sealed slot $sealedName")
        val back = read()
        if (back == null || !back.contentEquals(plain)) {
            prefs.edit().remove(sealedName).commitOrThrow("sealed slot rollback")
            return false
        }
        prefs.edit().remove(legacyName).commitOrThrow("legacy slot $legacyName")
        return true
    }
}

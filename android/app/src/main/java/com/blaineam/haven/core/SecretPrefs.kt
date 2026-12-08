package com.blaineam.haven.core

import android.content.SharedPreferences

/**
 * Text secrets that live in an ordinary preferences file (relay tokens, TURN passwords), sealed under
 * the Android Keystore with the same cipher [SealedPrefSlot] uses. Each preferences file gets its own Keystore key
 * ([scope] names it). A plaintext value left by an older build is read as before and sealed on the next
 * write or [migrate]; a sealed value that cannot be opened reads as absent and is never overwritten
 * with plaintext.
 */
internal object SecretPrefs {
    /** Swapped for a software cipher in tests. */
    @Volatile internal var cipherFactory: (scope: String, prefs: SharedPreferences) -> ValueCipher = { scope, p ->
        AndroidKeystoreCipher(
            allowCreate = { p.all.keys.none { it.endsWith(SEALED_SUFFIX) } },
            aesAlias = "haven.prefs.$scope.aes.v1",
            macAlias = "haven.prefs.$scope.mac.v1",
        )
    }

    internal const val SEALED_SUFFIX = ".sealed"

    private fun tag(name: String) = "secret:$name"
    private fun enc(b: ByteArray) = java.util.Base64.getEncoder().encodeToString(b)
    private fun dec(s: String) = java.util.Base64.getDecoder().decode(s)

    /** The sealed value; when none exists, an older build's plaintext value (stored as the raw string). */
    fun get(prefs: SharedPreferences, scope: String, name: String): String? {
        prefs.getString(name + SEALED_SUFFIX, null)?.let { sealed ->
            return runCatching { cipherFactory(scope, prefs).open(tag(name), dec(sealed)).toString(Charsets.UTF_8) }.getOrNull()
        }
        return prefs.getString(name, null)
    }

    /** True when the value was stored (sealed, or plain only if the Keystore is unavailable and nothing is sealed yet). */
    fun put(prefs: SharedPreferences, scope: String, name: String, value: String): Boolean {
        val sealed = runCatching { cipherFactory(scope, prefs).seal(tag(name), value.toByteArray(Charsets.UTF_8)) }.getOrNull()
        if (sealed == null) {
            if (prefs.contains(name + SEALED_SUFFIX)) return false   // never plaintext beside a sealed value
            prefs.edit().putString(name, value).apply()
            return true
        }
        prefs.edit().putString(name + SEALED_SUFFIX, enc(sealed)).remove(name).apply()
        return true
    }

    /** Seal an older build's plaintext value; the plaintext goes only after the sealed copy reads back. */
    fun migrate(prefs: SharedPreferences, scope: String, name: String) {
        runCatching {
            if (prefs.contains(name + SEALED_SUFFIX)) {
                if (prefs.contains(name) && get(prefs, scope, name) != null) prefs.edit().remove(name).commitOrThrow(name)
                return
            }
            val plain = prefs.getString(name, null) ?: return
            val sealed = cipherFactory(scope, prefs).seal(tag(name), plain.toByteArray(Charsets.UTF_8))
            prefs.edit().putString(name + SEALED_SUFFIX, enc(sealed)).commitOrThrow(name)
            if (get(prefs, scope, name) == plain) prefs.edit().remove(name).commitOrThrow(name)
            else prefs.edit().remove(name + SEALED_SUFFIX).commitOrThrow(name)
        }
    }
}

package com.blaineam.haven.core

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The cryptographic half of [KeystorePrefs], split out so the store's behaviour is unit-testable on
 * the JVM (the Android Keystore is not available there) while production uses [AndroidKeystoreCipher].
 */
internal interface ValueCipher {
    /** Deterministic, non-reversible stand-in for a preference NAME, so names don't sit in the clear. */
    fun tag(name: String): String
    /** Seal [plain] bound to [tag] (as authenticated data): a sealed value cannot be moved to another name. */
    fun seal(tag: String, plain: ByteArray): ByteArray
    /** Open a value sealed under [tag]. THROWS if it can't be opened — never confuse that with "absent". */
    fun open(tag: String, sealed: ByteArray): ByteArray
}

/** Commit and fail loudly: `apply()` is skipped by the `Runtime.exit(0)` the restart paths use, which can lose an identity write. */
internal fun SharedPreferences.Editor.commitOrThrow(what: String) {
    if (!commit()) throw IllegalStateException("could not persist $what")
}

/**
 * Key-provisioning policy, kept pure so it is unit-testable: an existing key is used; a MISSING key is
 * only created when [allowCreate] (the store holds no entries yet). A missing key over a store that
 * already has data means the key was lost or regenerated, and silently minting a fresh one would make
 * every existing entry look absent and let the caller create a throwaway identity — so it throws.
 */
internal fun <T : Any> provisionKey(existing: T?, allowCreate: Boolean, what: String, create: () -> T): T =
    existing ?: if (allowCreate) create() else throw IllegalStateException(
        "$what is missing but the identity store already has data; refusing to create a new key over it")

/**
 * AES-256-GCM values + HMAC-SHA256 name tags, both keys generated inside and never leaving the Android
 * Keystore (not exportable, no user-auth requirement — same posture as the Jetpack security-crypto
 * store this replaces). Keys are created ONLY while the store is empty ([allowCreate]); a lost key over
 * existing data fails loudly instead of reading as empty. Note this guards against a lost KEY; it does
 * not make the Keystore itself more available than before.
 */
internal class AndroidKeystoreCipher(
    private val allowCreate: () -> Boolean,
    private val aesAlias: String = AES_ALIAS,
    private val macAlias: String = MAC_ALIAS,
) : ValueCipher {
    private fun keyStore(): KeyStore = KeyStore.getInstance(PROVIDER).apply { load(null) }

    private fun aesKey(): SecretKey = synchronized(lock) {
        provisionKey(keyStore().getKey(aesAlias, null) as? SecretKey, allowCreate(), "AES key $aesAlias") {
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER)
            gen.init(
                KeyGenParameterSpec.Builder(aesAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            gen.generateKey()
        }
    }

    private fun macKey(): SecretKey = synchronized(lock) {
        provisionKey(keyStore().getKey(macAlias, null) as? SecretKey, allowCreate(), "MAC key $macAlias") {
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, PROVIDER)
            gen.init(KeyGenParameterSpec.Builder(macAlias, KeyProperties.PURPOSE_SIGN).build())
            gen.generateKey()
        }
    }

    override fun tag(name: String): String {
        val mac = Mac.getInstance("HmacSHA256").apply { init(macKey()) }
        return mac.doFinal(name.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }

    override fun seal(tag: String, plain: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, aesKey())
        c.updateAAD(tag.toByteArray(Charsets.UTF_8))
        return c.iv + c.doFinal(plain)
    }

    override fun open(tag: String, sealed: ByteArray): ByteArray {
        require(sealed.size > IV_BYTES) { "sealed value too short" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, aesKey(), GCMParameterSpec(128, sealed, 0, IV_BYTES))
        c.updateAAD(tag.toByteArray(Charsets.UTF_8))
        return c.doFinal(sealed, IV_BYTES, sealed.size - IV_BYTES)
    }

    companion object {
        const val PROVIDER = "AndroidKeyStore"
        const val AES_ALIAS = "haven.identity.aes.v2"
        const val MAC_ALIAS = "haven.identity.mac.v2"
        private const val IV_BYTES = 12
        private val lock = Any()
    }
}

/**
 * A small encrypted [SharedPreferences] for the identity secrets, replacing the deprecated
 * `EncryptedSharedPreferences`. Names are HMAC-tagged and string values are AES-GCM sealed (bound to
 * their name), then kept in an ordinary private preferences file.
 *
 * Deliberately narrow: only the String operations the identity stores use (`getString`, `contains`, and
 * an editor with `putString`/`remove`/`clear`) exist. Everything else throws
 * [UnsupportedOperationException] rather than silently storing something unencrypted. A value that is
 * present but cannot be opened THROWS from [getString]; it is never returned as the default. Together
 * with [AndroidKeystoreCipher] refusing to mint keys over existing data, a failed read is not mistaken
 * for an absent identity by this class (callers must still not swallow the exception — see [HavenCore]).
 */
internal class KeystorePrefs(
    private val backing: SharedPreferences,
    private val cipher: ValueCipher,
) : SharedPreferences {

    override fun getString(key: String, defValue: String?): String? {
        val tag = cipher.tag(key)
        val raw = backing.getString(tag, null) ?: return defValue
        return String(cipher.open(tag, Base64.getDecoder().decode(raw)), Charsets.UTF_8)
    }

    override fun contains(key: String): Boolean = backing.contains(cipher.tag(key))

    override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
        private val puts = LinkedHashMap<String, String>()
        private val removals = LinkedHashSet<String>()
        private var clearAll = false

        override fun putString(key: String, value: String?): SharedPreferences.Editor = apply {
            if (value == null) remove(key) else { puts[key] = value; removals.remove(key) }
        }

        override fun remove(key: String): SharedPreferences.Editor = apply { puts.remove(key); removals.add(key) }
        override fun clear(): SharedPreferences.Editor = apply { clearAll = true; puts.clear(); removals.clear() }

        private fun stage(): SharedPreferences.Editor {
            val e = backing.edit()
            if (clearAll) e.clear()
            for (k in removals) e.remove(cipher.tag(k))
            for ((k, v) in puts) {
                val tag = cipher.tag(k)
                e.putString(tag, Base64.getEncoder().encodeToString(cipher.seal(tag, v.toByteArray(Charsets.UTF_8))))
            }
            return e
        }

        override fun commit(): Boolean = stage().commit()
        override fun apply() { stage().apply() }

        override fun putStringSet(key: String, values: MutableSet<String>?) = unsupported()
        override fun putInt(key: String, value: Int) = unsupported()
        override fun putLong(key: String, value: Long) = unsupported()
        override fun putFloat(key: String, value: Float) = unsupported()
        override fun putBoolean(key: String, value: Boolean) = unsupported()
    }

    override fun getAll(): MutableMap<String, *> = unsupported()
    override fun getStringSet(key: String, defValues: MutableSet<String>?): MutableSet<String>? = unsupported()
    override fun getInt(key: String, defValue: Int): Int = unsupported()
    override fun getLong(key: String, defValue: Long): Long = unsupported()
    override fun getFloat(key: String, defValue: Float): Float = unsupported()
    override fun getBoolean(key: String, defValue: Boolean): Boolean = unsupported()
    override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = Unit
    override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = Unit

    private fun unsupported(): Nothing = throw UnsupportedOperationException("KeystorePrefs stores strings only")
}

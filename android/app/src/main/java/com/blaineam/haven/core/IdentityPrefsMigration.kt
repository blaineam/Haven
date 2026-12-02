package com.blaineam.haven.core

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.io.File
import java.security.KeyStore

/**
 * Opens the two identity stores ([HavenCore]'s `haven.identity`, [SeedlessStore]'s `haven.seedless`) on
 * [KeystorePrefs] and, once, moves anything an older build kept in the deprecated
 * `EncryptedSharedPreferences` across.
 *
 * The migration is built so a failure can never cost an identity:
 *  - the legacy file is only READ until every value has been written to the new store AND read back
 *    equal; only then is it deleted;
 *  - if the new store already holds a name, it wins (never overwritten by an older value);
 *  - any legacy read error, non-string value, or write/verify failure leaves the legacy store untouched
 *    and the app keeps working from it next launch (the migration simply retries).
 *
 * `androidx.security:security-crypto` stays as a dependency ONLY for this read; drop it (and this
 * file's legacy half) once old installs have had time to upgrade.
 */
internal object IdentityPrefsMigration {
    private const val TAG = "IdentityPrefs"
    private const val LEGACY_MASTER_KEY_ALIAS = "_androidx_security_master_key_"
    private val STORES = listOf("haven.identity", "haven.seedless")

    /** Pure migration step, JVM-testable. Returns true when the legacy store is gone afterwards. */
    fun migrate(legacy: () -> SharedPreferences, target: SharedPreferences, deleteLegacy: () -> Unit): Boolean {
        val old: Map<String, *> = try { legacy().all } catch (e: Throwable) {
            Log.w(TAG, "legacy store unreadable; keeping it", e); return false
        }
        if (old.values.any { it !is String }) { Log.w(TAG, "legacy store has non-string values; keeping it"); return false }
        val wrote = LinkedHashMap<String, String>()
        try {
            for ((k, v) in old) {
                if (!target.contains(k)) wrote[k] = v as String
            }
            if (wrote.isNotEmpty()) {
                val e = target.edit()
                for ((k, v) in wrote) e.putString(k, v)
                if (!e.commit()) return false
            }
            for ((k, v) in wrote) if (target.getString(k, null) != v) return false
        } catch (e: Throwable) {
            Log.w(TAG, "migration write/verify failed; keeping legacy store", e); return false
        }
        deleteLegacy()
        return true
    }

    @Synchronized
    fun open(context: Context, name: String): SharedPreferences {
        val app = context.applicationContext
        val target = KeystorePrefs(app.getSharedPreferences("$name.ks", Context.MODE_PRIVATE), AndroidKeystoreCipher())
        if (legacyFile(app, name).exists()) {
            val done = runCatching {
                migrate(
                    legacy = { legacyPrefs(app, name) },
                    target = target,
                    deleteLegacy = { deleteLegacy(app, name) },
                )
            }.getOrDefault(false)
            if (done && STORES.none { legacyFile(app, it).exists() }) dropLegacyMasterKey()
        }
        return target
    }

    private fun legacyFile(app: Context, name: String) = File(app.dataDir, "shared_prefs/$name.xml")

    @Suppress("DEPRECATION")
    private fun legacyPrefs(app: Context, name: String): SharedPreferences {
        val masterKey = MasterKey.Builder(app).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        return EncryptedSharedPreferences.create(
            app, name, masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
    }

    private fun deleteLegacy(app: Context, name: String) {
        runCatching { legacyPrefs(app, name).edit().clear().commit() }
        app.deleteSharedPreferences(name)
    }

    private fun dropLegacyMasterKey() {
        runCatching {
            KeyStore.getInstance(AndroidKeystoreCipher.PROVIDER).apply { load(null) }.deleteEntry(LEGACY_MASTER_KEY_ALIAS)
        }
    }
}

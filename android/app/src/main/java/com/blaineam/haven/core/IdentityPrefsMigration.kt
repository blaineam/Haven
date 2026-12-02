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
 * Hard rules, because the value being moved is the account identity:
 *  - **Never hand back an empty store while a legacy store still exists.** If the legacy store can't be
 *    read or migrated (after a few retries) [open] THROWS, so the app fails loudly and retryably, as it
 *    did before, instead of letting `HavenCore` mint a throwaway identity next to the real one.
 *  - **Never delete the legacy store until EVERY legacy value is verifiably in the new store.** That
 *    means each key is read back (decrypted) from the new store and compared to the legacy value — not
 *    merely "present". If both stores hold a key with different values, nothing is deleted and [open]
 *    throws; neither side silently wins.
 *  - The legacy store is read-only until that verification passes, so a kill at any point (including
 *    between the new store's commit and the legacy delete) leaves a state the next launch completes.
 *
 * `androidx.security:security-crypto` stays as a dependency ONLY for this read; drop it (and this
 * file's legacy half) once old installs have had time to upgrade.
 */
internal object IdentityPrefsMigration {
    private const val TAG = "IdentityPrefs"
    private const val LEGACY_MASTER_KEY_ALIAS = "_androidx_security_master_key_"
    private val STORES = listOf("haven.identity", "haven.seedless")

    /** Keys may be created only when every identity store's backing file is empty. */
    fun keysMayBeCreated(backings: List<SharedPreferences>): Boolean = backings.all { it.all.isEmpty() }

    /** One migration attempt, JVM-testable. True only when the legacy store is verifiably fully copied and deleted. */
    fun migrate(
        legacy: () -> SharedPreferences,
        target: SharedPreferences,
        legacyEntryCount: (() -> Int)? = null,
        deleteLegacy: () -> Unit,
    ): Boolean {
        try {
            val old: Map<String, *> = legacy().all
            if (old.values.any { it !is String }) { Log.w(TAG, "legacy store has non-string values; keeping it"); return false }
            // The library can quietly drop entries it can't decrypt (e.g. after it regenerates a damaged
            // keyset). Cross-check against the raw entry count so a partial read can never look complete.
            legacyEntryCount?.invoke()?.let { n ->
                if (n != old.size) { Log.e(TAG, "legacy store has $n entries but only ${old.size} decrypted; keeping it"); return false }
            }
            val pending = LinkedHashMap<String, String>()
            for ((k, v) in old) {
                if (target.contains(k)) {
                    // Both stores hold this name: only fine when they agree (e.g. a previous attempt was
                    // killed after committing but before deleting). A mismatch is never auto-resolved.
                    if (target.getString(k, null) != v) { Log.e(TAG, "legacy and new store disagree on a value; keeping both"); return false }
                } else pending[k] = v as String
            }
            if (pending.isNotEmpty()) {
                val e = target.edit()
                for ((k, v) in pending) e.putString(k, v)
                if (!e.commit()) return false
            }
            // Verify EVERY legacy value by decrypting it back out of the new store.
            for ((k, v) in old) if (target.getString(k, null) != v) return false
        } catch (e: Throwable) {
            Log.w(TAG, "migration attempt failed; keeping legacy store", e); return false
        }
        deleteLegacy()
        return true
    }

    /**
     * Run [attempt] until it succeeds (up to [attempts] tries, pausing between) when a legacy store
     * exists; THROW if it never does. Returning normally means it is safe to use the new store.
     */
    fun ensureMigrated(
        legacyExists: Boolean,
        attempts: Int = 3,
        pauseMs: Long = 250,
        sleep: (Long) -> Unit = { Thread.sleep(it) },
        attempt: () -> Boolean,
    ) {
        if (!legacyExists) return
        repeat(attempts) { i ->
            if (runCatching { attempt() }.getOrDefault(false)) return
            if (i < attempts - 1) sleep(pauseMs)
        }
        throw IllegalStateException(
            "identity store migration incomplete; refusing to start with an empty identity store (legacy data is untouched)")
    }

    /**
     * Destroy every identity store and the Keystore keys that seal them, for the recovery screen's explicit
     * "erase this identity". Works even when the stores cannot be opened (that is why it exists). THROWS if
     * anything survives, so the caller never restarts into a half-erased state.
     */
    internal fun eraseWith(
        names: List<String>,
        deleteStore: (String) -> Unit,
        storeExists: (String) -> Boolean,
        aliases: List<String>,
        deleteAlias: (String) -> Unit,
        aliasExists: (String) -> Boolean,
    ) {
        val stores = names.flatMap { listOf(it, "$it.ks") }
        // Keys FIRST: any interruption then leaves "store data without its key" (the launch gate throws and
        // shows the recovery screen) or nothing at all — never an empty store that opens as valid.
        aliases.forEach { runCatching { deleteAlias(it) } }
        // A key that survives means the stores are still openable: stop BEFORE touching them, so a failed alias
        // delete can never leave empty stores next to a live key (which would look like a fresh identity).
        val keysLeft = aliases.filter(aliasExists)
        if (keysLeft.isNotEmpty()) throw IllegalStateException("identity erase incomplete (${keysLeft.size} key(s) remain; stores untouched)")
        stores.forEach { runCatching { deleteStore(it) } }
        val left = stores.filter(storeExists) + aliases.filter(aliasExists)
        if (left.isNotEmpty()) throw IllegalStateException("identity erase incomplete (${left.size} item(s) remain)")
    }

    fun eraseAll(context: Context) {
        val app = context.applicationContext
        val ks = KeyStore.getInstance(AndroidKeystoreCipher.PROVIDER).apply { load(null) }
        eraseWith(
            names = STORES,
            deleteStore = { app.deleteSharedPreferences(it) },
            storeExists = { File(app.dataDir, "shared_prefs/$it.xml").exists() || File(app.dataDir, "shared_prefs/$it.bak").exists() },
            aliases = listOf(AndroidKeystoreCipher.AES_ALIAS, AndroidKeystoreCipher.MAC_ALIAS, LEGACY_MASTER_KEY_ALIAS),
            deleteAlias = { ks.deleteEntry(it) },
            aliasExists = { ks.containsAlias(it) },
        )
    }

    @Synchronized
    fun open(
        context: Context,
        name: String,
        allNames: List<String> = STORES,
        masterKeyAlias: String = LEGACY_MASTER_KEY_ALIAS,
        aesAlias: String = AndroidKeystoreCipher.AES_ALIAS,
        macAlias: String = AndroidKeystoreCipher.MAC_ALIAS,
    ): SharedPreferences {
        val app = context.applicationContext
        val backing = app.getSharedPreferences("$name.ks", Context.MODE_PRIVATE)
        // The Keystore aliases are SHARED by every identity store, so creation is allowed only while ALL of
        // them are empty. An empty store next to a populated one must never mint a key the populated one lacks.
        val allBackings = allNames.map { app.getSharedPreferences("$it.ks", Context.MODE_PRIVATE) }
        val target = KeystorePrefs(backing, AndroidKeystoreCipher({ keysMayBeCreated(allBackings) }, aesAlias, macAlias))
        val legacyExists = legacyFile(app, name).exists()
        ensureMigrated(legacyExists) {
            migrate(
                legacy = { legacyPrefs(app, name, masterKeyAlias) },
                target = target,
                legacyEntryCount = { rawLegacyEntryCount(app, name) },
                deleteLegacy = { deleteLegacy(app, name, masterKeyAlias) },
            )
        }
        if (legacyExists && allNames.none { legacyFile(app, it).exists() }) dropLegacyMasterKey(masterKeyAlias)
        return target
    }

    /** Data entries physically present in the legacy file (its two reserved keyset records excluded). */
    private fun rawLegacyEntryCount(app: Context, name: String): Int =
        app.getSharedPreferences(name, Context.MODE_PRIVATE).all.keys.count { !it.startsWith("__androidx_security_crypto_encrypted_prefs_") }

    private fun legacyFile(app: Context, name: String) = File(app.dataDir, "shared_prefs/$name.xml")

    @Suppress("DEPRECATION")
    private fun legacyPrefs(app: Context, name: String, alias: String): SharedPreferences {
        val masterKey = MasterKey.Builder(app, alias).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        return EncryptedSharedPreferences.create(
            app, name, masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
    }

    private fun deleteLegacy(app: Context, name: String, alias: String) {
        runCatching { legacyPrefs(app, name, alias).edit().clear().commit() }
        app.deleteSharedPreferences(name)
    }

    private fun dropLegacyMasterKey(alias: String) {
        runCatching {
            KeyStore.getInstance(AndroidKeystoreCipher.PROVIDER).apply { load(null) }.deleteEntry(alias)
        }
    }
}

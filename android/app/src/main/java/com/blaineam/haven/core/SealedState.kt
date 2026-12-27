package com.blaineam.haven.core

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * At-rest sealing for the engine state file (circles, keys, message history).
 *
 * The state used to sit in `filesDir` as plaintext — private to the app, but readable by anything that
 * could copy the app's files (a rooted phone, a forensic image, a backup bug). It is now AES-256-GCM
 * sealed with a random 32-byte DATA key, and that data key is stored only WRAPPED by a non-exportable
 * Android Keystore key ([KeystoreKeyWrapper]) — the same posture as the identity store ([KeystorePrefs]).
 *
 * Never-lose-data rules, all enforced here and covered by `SealedStateTest`:
 *  * legacy plaintext is READ, migrated with write-temp → fsync → read-back-and-open → rename, and only
 *    then deleted; any failure leaves the plaintext exactly as it was;
 *  * a data key is minted only when there is neither a wrapped key nor any sealed state — never over
 *    existing sealed data (that would make it unreadable for good);
 *  * if the Keystore cannot unwrap the key, sealed state is reported UNREADABLE and every write is
 *    refused for the rest of the process, so an empty engine can never overwrite the real state;
 *  * a file the key can never open (damaged), or one older than what this device last wrote, is MOVED
 *    ASIDE under a new name and the load says the history is MISSING. It used to stay in place with every
 *    write refused, at every launch: whatever arrived or was written from then on was gone at the next one;
 *  * with no Keystore at all and no sealed state yet, it keeps working on the legacy plaintext file
 *    (today's behaviour) rather than failing.
 *
 * The format is byte-for-byte the core's state box (`haven_p2p::statebox`, FFI `seal_state` /
 * `open_state`): `HSS1` ‖ 12-byte nonce ‖ AES-256-GCM ciphertext ‖ 16-byte tag, associated data
 * `haven-engine-state-at-rest-v1`. It is implemented here in javax.crypto so the app does not need a
 * rebuilt native library for it, and a later switch to the FFI functions needs no migration.
 */
object SealedState {
    private val MAGIC = "HSS1".toByteArray(Charsets.US_ASCII)
    private val AAD = "haven-engine-state-at-rest-v1".toByteArray(Charsets.US_ASCII)
    private const val IV_BYTES = 12
    private const val TAG_BYTES = 16
    const val KEY_BYTES = 32

    private val MAGIC2 = "HSS2".toByteArray(Charsets.US_ASCII)
    private val AAD2 = "haven-engine-state-at-rest-v2".toByteArray(Charsets.US_ASCII)

    private fun startsWith(b: ByteArray, m: ByteArray) = b.size >= m.size && m.indices.all { b[it] == m[it] }

    fun isSealed(b: ByteArray): Boolean =
        (b.size >= MAGIC.size + IV_BYTES + TAG_BYTES && startsWith(b, MAGIC)) ||
            (b.size >= MAGIC2.size + 8 + IV_BYTES + TAG_BYTES && startsWith(b, MAGIC2))

    private fun aad2(generation: Long): ByteArray =
        AAD2 + java.nio.ByteBuffer.allocate(8).putLong(generation).array()

    /** Seal at [generation] (`HSS2`: the generation is part of what the seal authenticates). Same bytes as the core's `seal_state_gen`. */
    fun sealGen(key: ByteArray, plain: ByteArray, generation: Long): ByteArray {
        val iv = ByteArray(IV_BYTES).also { SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, iv))
        c.updateAAD(aad2(generation))
        return MAGIC2 + java.nio.ByteBuffer.allocate(8).putLong(generation).array() + iv + c.doFinal(plain)
    }

    class Opened(val generation: Long, val plain: ByteArray)

    /** Open either form (an `HSS1` blob is generation 0). THROWS when it does not open. */
    fun openGen(key: ByteArray, sealed: ByteArray): Opened {
        if (startsWith(sealed, MAGIC2) && isSealed(sealed)) {
            val generation = java.nio.ByteBuffer.wrap(sealed, MAGIC2.size, 8).long
            val off = MAGIC2.size + 8
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, sealed, off, IV_BYTES))
            c.updateAAD(aad2(generation))
            return Opened(generation, c.doFinal(sealed, off + IV_BYTES, sealed.size - off - IV_BYTES))
        }
        return Opened(0L, open(key, sealed))
    }

    enum class Verdict { USE_SEALED, MIGRATE_PLAINTEXT, REFUSE_DOWNGRADE, REFUSE_ROLLBACK }

    /** The core's single load rule (`state_load_check`), mirrored. */
    fun checkLoad(fileIsSealed: Boolean, openedGeneration: Long?, storedGeneration: Long, sealedOnce: Boolean): Verdict {
        if (!fileIsSealed) return if (sealedOnce || storedGeneration > 0) Verdict.REFUSE_DOWNGRADE else Verdict.MIGRATE_PLAINTEXT
        if (openedGeneration == null) return Verdict.REFUSE_DOWNGRADE
        return if (openedGeneration < storedGeneration) Verdict.REFUSE_ROLLBACK else Verdict.USE_SEALED
    }

    fun seal(key: ByteArray, plain: ByteArray): ByteArray {
        val iv = ByteArray(IV_BYTES).also { SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, iv))
        c.updateAAD(AAD)
        return MAGIC + iv + c.doFinal(plain)
    }

    /** Open a sealed blob. THROWS when it is not sealed, was sealed under another key, or was altered. */
    fun open(key: ByteArray, sealed: ByteArray): ByteArray {
        require(sealed.size >= MAGIC.size + IV_BYTES + TAG_BYTES && startsWith(sealed, MAGIC)) { "not a sealed state blob" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, sealed, MAGIC.size, IV_BYTES))
        c.updateAAD(AAD)
        val off = MAGIC.size + IV_BYTES
        return c.doFinal(sealed, off, sealed.size - off)
    }
}

/** Wraps the data key. Production: [KeystoreKeyWrapper]; tests use a software stand-in. */
internal interface KeyWrapper {
    fun wrap(key: ByteArray): ByteArray
    /** THROWS when the wrapping key is missing or the blob does not open — never "absent". */
    fun unwrap(wrapped: ByteArray): ByteArray
}

/** AES-GCM wrapping under a non-exportable Android Keystore key, created only when [allowCreate]. */
internal class KeystoreKeyWrapper(
    private val allowCreate: () -> Boolean,
    private val alias: String = ALIAS,
) : KeyWrapper {
    private fun key(): SecretKey = synchronized(lock) {
        val ks = KeyStore.getInstance(AndroidKeystoreCipher.PROVIDER).apply { load(null) }
        provisionKey(ks.getKey(alias, null) as? SecretKey, allowCreate(), "state wrap key $alias") {
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, AndroidKeystoreCipher.PROVIDER)
            gen.init(
                KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            gen.generateKey()
        }
    }

    override fun wrap(key: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, key())
        c.updateAAD(AAD)
        return c.iv + c.doFinal(key)
    }

    override fun unwrap(wrapped: ByteArray): ByteArray {
        require(wrapped.size > 12) { "wrapped key too short" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, wrapped, 0, 12))
        c.updateAAD(AAD)
        return c.doFinal(wrapped, 12, wrapped.size - 12)
    }

    companion object {
        const val ALIAS = "haven.state.wrap.v1"
        private val AAD = "haven.state.key".toByteArray(Charsets.UTF_8)
        private val lock = Any()
    }
}

/**
 * The device's state data key: unwrapped from [file], or minted (and stored wrapped) when nothing exists
 * yet. Null means UNAVAILABLE — the Keystore refused, or a key would have to be minted over sealed data.
 */
internal class StateKey(
    private val file: File,
    private val wrapper: KeyWrapper,
    /** True when any sealed state exists that a NEW key could not open. */
    private val sealedDataExists: () -> Boolean,
    /**
     * Called when the wrapped key file is ABSENT while sealed state exists: no key can ever open that
     * state (a restore or transfer brought the data without the device-bound key). It must move the
     * sealed files aside, keeping them, and return true when none is left; the key is then minted and the
     * app starts from the account and re-syncs. Never called when the key file exists but the Keystore
     * cannot unwrap it (that is a transient failure, and stays unavailable). Null = never mint over data.
     */
    private val quarantineUnopenable: (() -> Boolean)? = null,
) {
    @Volatile private var cached: ByteArray? = null

    @Synchronized fun get(): ByteArray? {
        cached?.let { return it }
        if (file.exists()) {
            val k = runCatching { wrapper.unwrap(file.readBytes()) }.getOrNull()?.takeIf { it.size == SealedState.KEY_BYTES }
            cached = k
            return k
        }
        if (sealedDataExists()) {
            // Never mint over data a new key could not open, unless it is quarantined (kept, not deleted).
            if (quarantineUnopenable?.invoke() != true || sealedDataExists()) return null
        }
        val fresh = ByteArray(SealedState.KEY_BYTES).also { SecureRandom().nextBytes(it) }
        val wrapped = runCatching { wrapper.wrap(fresh) }.getOrNull() ?: return null
        val ok = runCatching {
            StateFiles.writeAtomicVerified(file, wrapped) { tmp ->
                wrapper.unwrap(tmp.readBytes()).contentEquals(fresh)
            }
        }.isSuccess
        if (!ok) return null
        cached = fresh
        return fresh
    }
}

/**
 * What this device last wrote: the highest sealed generation and whether it ever sealed. Kept where
 * whoever can replace the state file cannot write it (sealed under the Keystore).
 */
internal interface GenerationRecord {
    fun generation(): Long
    fun sealedOnce(): Boolean
    fun store(generation: Long)
}

/** No record kept: rollback/downgrade checks are inert (tests of the file mechanics only). */
internal object NoGenerationRecord : GenerationRecord {
    override fun generation() = 0L
    override fun sealedOnce() = false
    override fun store(generation: Long) {}
}

/** The record in sealed preferences ([SecretPrefs]); a missing or unreadable record reads as "never sealed". */
internal class PrefsGenerationRecord(
    private val prefs: android.content.SharedPreferences,
    private val name: String,
) : GenerationRecord {
    private fun read(): Long = SecretPrefs.get(prefs, "state", name)?.toLongOrNull() ?: 0L
    override fun generation() = read()
    override fun sealedOnce() = read() > 0L
    override fun store(generation: Long) { SecretPrefs.put(prefs, "state", name, generation.toString()) }
}

/**
 * One state file, sealed at [sealedFile], with [legacyFile] the plaintext it replaces.
 */
internal class SealedStateFile(
    val sealedFile: File,
    val legacyFile: File,
    private val key: StateKey,
    private val record: GenerationRecord = NoGenerationRecord,
) {
    sealed interface Load {
        data object Absent : Load
        /** [bytes] are the plaintext state; [fromLegacy] when they came from the unsealed file. */
        class Loaded(val bytes: ByteArray, val fromLegacy: Boolean) : Load
        /** Sealed state exists and can't be opened NOW (the Keystore refused, the file can't be read). Writes are refused from here on. */
        data object Unreadable : Load
        /** This device had a history and starts without it; the file is kept beside. [earlier] is its content
         *  when it opened but is older than what this device last wrote (to be merged, never booted on). */
        class Missing(val earlier: ByteArray?) : Load
    }

    /** What the history was before it last got suddenly smaller. */
    val copies = HistoryCopies(sealedFile.parentFile ?: File("."), sealedFile.nameWithoutExtension)

    /** What a kept copy holds, whatever its generation: it is merged, never booted on. */
    fun openCopy(copy: HistoryCopies.Copy): ByteArray? = runCatching {
        val raw = copy.file.readBytes()
        val k = key.get()
        if (SealedState.isSealed(raw)) k?.let { SealedState.openGen(it, raw).plain } else raw.takeIf { k == null }
    }.getOrNull()

    /** Set once a sealed file failed to open: from then on nothing may be written over it. */
    @Volatile var writesBlocked = false
        private set

    fun load(): Load {
        if (sealedFile.exists()) {
            val k = key.get()
            val raw = if (k == null) null else runCatching { sealedFile.readBytes() }.getOrNull()
            if (k == null || raw == null) {
                // The quarantine may have moved it while getting the key: then there is nothing to protect.
                if (!sealedFile.exists()) return Load.Missing(null)
                writesBlocked = true
                return Load.Unreadable
            }
            val opened = runCatching { SealedState.openGen(k, raw) }.getOrNull()
            val verdict = SealedState.checkLoad(true, opened?.generation, record.generation(), record.sealedOnce())
            if (opened != null && verdict == SealedState.Verdict.USE_SEALED) return Load.Loaded(opened.plain, fromLegacy = false)
            return missing(sealedFile, opened?.plain)
        }
        if (legacyFile.exists()) {
            // A plaintext file after this device has sealed is a downgrade (or damage), not a migration.
            if (SealedState.checkLoad(false, null, record.generation(), record.sealedOnce()) != SealedState.Verdict.MIGRATE_PLAINTEXT) {
                return missing(legacyFile, null)
            }
            return Load.Loaded(legacyFile.readBytes(), fromLegacy = true)
        }
        return Load.Absent
    }

    private fun missing(file: File, earlier: ByteArray?): Load {
        if (setAside(file)) return Load.Missing(earlier)
        writesBlocked = true
        return Load.Unreadable
    }

    /** The loaded bytes opened and yet the engine could make nothing of them: keep the files under another
     *  name before anything is saved. False = could not be moved, and writes are refused from here on. */
    fun setAsideLoaded(): Boolean {
        val ok = listOf(sealedFile, legacyFile).filter { it.exists() }.all(::setAside)
        if (!ok) writesBlocked = true
        return ok
    }

    private fun setAside(f: File): Boolean =
        f.renameTo(File(f.parentFile, "${f.nameWithoutExtension}.unreadable-${System.currentTimeMillis()}-${f.extension}"))

    /**
     * Persist [produce]'s snapshot. Sealed when a key is available; the legacy plaintext file is then
     * removed, but only after the sealed copy was read back and opened to the same bytes. Without a key
     * (no Keystore) and with no sealed file yet, falls back to the plaintext file. THROWS when the write is
     * refused or fails, so callers that need durability (history resync) can tell.
     */
    @Synchronized fun save(snapshot: () -> ByteArray) {
        // (One at a time, record included: two savers numbering at once could leave the file behind the record,
        // which the next load refuses.) Nothing at all is never an engine's state.
        val produce = { snapshot().also { check(it.isNotEmpty()) { "empty engine state; not saved" } } }
        if (writesBlocked) throw IllegalStateException("sealed state is unreadable; refusing to overwrite it")
        val k = key.get()
        if (k == null) {
            if (sealedFile.exists()) throw IllegalStateException("state key unavailable; refusing to overwrite sealed state")
            keepingACopy { kept -> StateFiles.writeAtomicVerifiedFrom(legacyFile, produce) { tmp -> kept(legacyFile, tmp, null); true } }
            return
        }
        val migrating = legacyFile.exists()
        var plain: ByteArray? = null
        val generation = maxOf(record.generation(), 0L) + 1
        keepingACopy { kept ->
            StateFiles.writeAtomicVerifiedFrom(sealedFile, {
                produce().also { plain = it }.let { SealedState.sealGen(k, it, generation) }
            }) { tmp ->
                // Every write that is about to retire the plaintext proves the sealed copy opens first.
                val ok = !migrating || SealedState.openGen(k, tmp.readBytes()).plain.contentEquals(plain)
                if (ok) kept(if (sealedFile.exists()) sealedFile else legacyFile, tmp) { SealedState.seal(k, it) }
                ok
            }
        }
        // Only after the file write landed: a crash in between leaves the record at most one behind.
        record.store(generation)
        if (migrating) runCatching { legacyFile.delete() }
    }

    /** Runs [write], which says what is about to be replaced by what; a write that then fails keeps no copy. */
    private fun keepingACopy(write: ((File, File, ((ByteArray) -> ByteArray)?) -> Unit) -> Unit) {
        var copy: File? = null
        try {
            write { live, next, seal -> copy = copies.keepBefore(live, next.length(), seal) }
        } catch (e: Throwable) {
            copy?.delete()
            throw e
        }
    }

    /** Start over: every earlier version of this identity's history. */
    fun deleteCopies() {
        copies.erase()
        sealedFile.parentFile?.listFiles()?.filter { it.name.startsWith(sealedFile.nameWithoutExtension + ".unreadable-") }?.forEach { it.delete() }
    }

    fun delete() {
        deleteCopies()
        record.store(0L)
        runCatching { sealedFile.delete() }
        runCatching { legacyFile.delete() }
    }
}

package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A software stand-in for the Keystore wrapping key; [broken] simulates a Keystore that refuses. */
private class SoftWrapper(private val kek: ByteArray = ByteArray(32) { (it * 3).toByte() }) : KeyWrapper {
    var broken = false
    var wraps = 0
    override fun wrap(key: ByteArray): ByteArray {
        if (broken) throw IllegalStateException("keystore unavailable")
        wraps++
        val iv = ByteArray(12) { 1 }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(kek, "AES"), GCMParameterSpec(128, iv))
        return iv + c.doFinal(key)
    }
    override fun unwrap(wrapped: ByteArray): ByteArray {
        if (broken) throw IllegalStateException("keystore unavailable")
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(kek, "AES"), GCMParameterSpec(128, wrapped, 0, 12))
        return c.doFinal(wrapped, 12, wrapped.size - 12)
    }
}

class SealedStateTest {
    private lateinit var dir: File
    private lateinit var wrapper: SoftWrapper
    private val legacyBytes = "legacy engine state \u0000\u0001 with keys".toByteArray()

    @Before fun setUp() { dir = Files.createTempDirectory("sealed-state").toFile(); wrapper = SoftWrapper() }
    @After fun tearDown() { dir.deleteRecursively() }

    private val keyFile get() = File(dir, "haven_state_key.wrapped")
    private fun key() = StateKey(keyFile, wrapper) { dir.listFiles()?.any { it.name.endsWith(".sealed") } == true }
    private fun store(k: StateKey = key()) =
        SealedStateFile(File(dir, "haven_social_state_me.sealed"), File(dir, "haven_social_state_me.bin"), k)

    @Test fun sealing_round_trips_and_is_bound_to_its_key() {
        val k = ByteArray(32) { 9 }
        val s = SealedState.seal(k, legacyBytes)
        assertTrue(SealedState.isSealed(s))
        assertFalse("plaintext is not visible", String(s, Charsets.ISO_8859_1).contains("legacy engine state"))
        assertArrayEquals(legacyBytes, SealedState.open(k, s))
        assertFails { SealedState.open(ByteArray(32) { 8 }, s) }
        assertFails { SealedState.open(k, s.copyOf().also { it[it.size - 1] = (it[it.size - 1] + 1).toByte() }) }
        assertFails { SealedState.open(k, legacyBytes) }
        assertFalse("legacy JSON state is not sealed", SealedState.isSealed("{\"version\":3,\"circles\":[]}".toByteArray()))
        assertFalse(SealedState.isSealed("HSS1".toByteArray()))
    }

    /** Byte-compatible with the core's state box: HSS1 ‖ nonce ‖ AES-256-GCM(ct ‖ tag), AAD = the fixed label. */
    @Test fun the_format_is_the_cores_state_box() {
        val k = ByteArray(32) { 7 }
        val s = SealedState.seal(k, legacyBytes)
        assertArrayEquals("HSS1".toByteArray(), s.copyOfRange(0, 4))
        assertEquals(4 + 12 + legacyBytes.size + 16, s.size)
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, s, 4, 12))
        c.updateAAD("haven-engine-state-at-rest-v1".toByteArray())
        assertArrayEquals(legacyBytes, c.doFinal(s, 16, s.size - 16))
    }

    @Test fun legacy_plaintext_is_loaded_then_migrated_and_only_then_removed() {
        val st = store()
        st.legacyFile.writeBytes(legacyBytes)
        val loaded = st.load() as SealedStateFile.Load.Loaded
        assertTrue(loaded.fromLegacy); assertArrayEquals(legacyBytes, loaded.bytes)
        st.save { legacyBytes }
        assertFalse("plaintext removed after a verified sealed write", st.legacyFile.exists())
        assertTrue(st.sealedFile.exists())
        assertFalse(File(dir, "haven_social_state_me.sealed.tmp-write").exists())
        // A fresh process (new StateKey, same wrapped key on disk) opens it.
        val again = store().load() as SealedStateFile.Load.Loaded
        assertFalse(again.fromLegacy); assertArrayEquals(legacyBytes, again.bytes)
    }

    @Test fun without_a_keystore_the_plaintext_is_kept_and_still_written() {
        wrapper.broken = true
        val st = store()
        st.legacyFile.writeBytes(legacyBytes)
        assertTrue((st.load() as SealedStateFile.Load.Loaded).fromLegacy)
        st.save { "newer".toByteArray() }
        assertEquals("newer", st.legacyFile.readText())
        assertFalse(st.sealedFile.exists()); assertFalse(keyFile.exists())
    }

    @Test fun an_unopenable_sealed_file_is_never_overwritten() {
        store().save { legacyBytes }
        val sealedBefore = store().sealedFile.readBytes()
        wrapper.broken = true
        val st = store()
        assertEquals(SealedStateFile.Load.Unreadable, st.load())
        assertTrue(st.writesBlocked)
        assertFails { st.save { ByteArray(0) } }
        assertArrayEquals(sealedBefore, st.sealedFile.readBytes())
        assertFalse("no plaintext written beside it", st.legacyFile.exists())
    }

    @Test fun a_new_key_is_never_minted_over_sealed_data() {
        store().save { legacyBytes }
        val wrapsBefore = wrapper.wraps
        keyFile.delete()   // the wrapped key is lost
        val st = store()
        assertEquals(SealedStateFile.Load.Unreadable, st.load())
        assertNull(key().get())
        assertEquals("no fresh key was wrapped", wrapsBefore, wrapper.wraps)
        assertFalse(keyFile.exists())
        assertFails { st.save { legacyBytes } }
    }

    @Test fun a_failed_verification_leaves_the_target_untouched() {
        val target = File(dir, "x.sealed").apply { writeText("old") }
        assertFails { StateFiles.writeAtomicVerified(target, "new".toByteArray()) { false } }
        assertEquals("old", target.readText())
        assertFalse(File(dir, "x.sealed.tmp-write").exists())
    }

    @Test fun a_first_install_mints_one_key_and_reuses_it() {
        val k1 = key().get()!!
        val k2 = key().get()!!
        assertArrayEquals(k1, k2)
        assertEquals(1, wrapper.wraps)
    }

    private fun assertFails(block: () -> Unit) {
        try { block() } catch (_: Throwable) { return }
        fail("expected a failure")
    }
}

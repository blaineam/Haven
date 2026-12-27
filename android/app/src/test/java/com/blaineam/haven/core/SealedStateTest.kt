package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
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
    private fun key() = StateKey(keyFile, wrapper, sealedDataExists = { dir.listFiles()?.any { it.name.endsWith(".sealed") } == true })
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

    @Test fun restored_sealed_state_without_its_key_is_set_aside_and_the_app_can_write_again() {
        store().save { legacyBytes }
        val sealedBytes = File(dir, "haven_social_state_me.sealed").readBytes()
        keyFile.delete()   // a restore brought the data but not the device-bound key
        val k = StateKey(keyFile, wrapper, { dir.listFiles()?.any { it.name.endsWith(".sealed") } == true },
            { StateQuarantine.moveAside(dir, 1234L) })
        assertNotNull("a fresh key is minted", k.get())
        val kept = File(dir, "haven_social_state_me.unreadable-1234")
        assertTrue("the old state is kept, not deleted", kept.exists())
        assertArrayEquals(sealedBytes, kept.readBytes())
        assertFalse(File(dir, "haven_social_state_me.sealed").exists())
        val st = store(k)
        assertEquals(SealedStateFile.Load.Absent, st.load())
        st.save { legacyBytes }
        assertTrue(File(dir, "haven_social_state_me.sealed").exists())
    }

    @Test fun a_key_that_exists_but_will_not_unwrap_is_never_quarantined() {
        store().save { legacyBytes }
        wrapper.broken = true
        var called = false
        val k = StateKey(keyFile, wrapper, { true }, { called = true; true })
        assertNull(k.get())
        assertFalse("a transient Keystore failure must not set state aside", called)
        assertTrue(File(dir, "haven_social_state_me.sealed").exists())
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

    private class MemRecord : GenerationRecord {
        var gen = 0L
        override fun generation() = gen
        override fun sealedOnce() = gen > 0
        override fun store(generation: Long) { gen = generation }
    }
    private fun gstore(r: GenerationRecord) =
        SealedStateFile(File(dir, "haven_social_state_me.sealed"), File(dir, "haven_social_state_me.bin"), key(), r)

    @Test fun hss2_binds_the_generation_and_reads_old_hss1_as_generation_zero() {
        val k = ByteArray(32) { 7 }
        val s = SealedState.sealGen(k, legacyBytes, 5)
        assertArrayEquals("HSS2".toByteArray(), s.copyOfRange(0, 4))
        assertTrue(SealedState.isSealed(s))
        val o = SealedState.openGen(k, s)
        assertEquals(5L, o.generation); assertArrayEquals(legacyBytes, o.plain)
        assertFails { SealedState.openGen(k, s.copyOf().also { it[11] = (it[11].toInt() xor 1).toByte() }) }
        assertFails { SealedState.open(k, s) }
        assertEquals(0L, SealedState.openGen(k, SealedState.seal(k, legacyBytes)).generation)
    }

    @Test fun the_load_rule_matches_the_core() {
        assertEquals(SealedState.Verdict.MIGRATE_PLAINTEXT, SealedState.checkLoad(false, null, 0, false))
        assertEquals(SealedState.Verdict.REFUSE_DOWNGRADE, SealedState.checkLoad(false, null, 3, true))
        assertEquals(SealedState.Verdict.REFUSE_DOWNGRADE, SealedState.checkLoad(true, null, 0, false))
        assertEquals(SealedState.Verdict.REFUSE_ROLLBACK, SealedState.checkLoad(true, 2, 3, true))
        assertEquals(SealedState.Verdict.USE_SEALED, SealedState.checkLoad(true, 3, 3, true))
        assertEquals(SealedState.Verdict.USE_SEALED, SealedState.checkLoad(true, 0, 0, false))
    }

    @Test fun each_save_advances_the_generation_and_an_older_file_is_refused() {
        val r = MemRecord()
        val st = gstore(r)
        st.save { "one".toByteArray() }
        val first = st.sealedFile.readBytes()
        st.save { "two".toByteArray() }
        assertEquals(2L, r.gen)
        // The older sealed file is back (put there, or a restore): never booted on, handed over to be merged.
        st.sealedFile.writeBytes(first)
        val again = gstore(r)
        val missing = again.load() as SealedStateFile.Load.Missing
        assertArrayEquals("one".toByteArray(), missing.earlier)
        assertArrayEquals("the file is kept", first, setAside().single().readBytes())
        // ...and what comes next is saved, and loads. It used to be refused at every launch from then on.
        assertFalse(again.writesBlocked)
        again.save { "three".toByteArray() }
        assertArrayEquals("three".toByteArray(), (gstore(r).load() as SealedStateFile.Load.Loaded).bytes)
    }

    private fun setAside() = dir.listFiles()!!.filter { ".unreadable-" in it.name }

    @Test fun a_damaged_file_is_kept_aside_and_the_next_save_works() {
        val r = MemRecord()
        gstore(r).save { "history".toByteArray() }
        val st = gstore(r)
        val damaged = st.sealedFile.readBytes().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        st.sealedFile.writeBytes(damaged)
        assertNull((st.load() as SealedStateFile.Load.Missing).earlier)
        assertArrayEquals(damaged, setAside().single().readBytes())
        st.save { "since then".toByteArray() }
        assertArrayEquals("since then".toByteArray(), (gstore(r).load() as SealedStateFile.Load.Loaded).bytes)
    }

    @Test fun bytes_the_engine_cannot_use_are_kept_before_anything_is_saved() {
        val r = MemRecord()
        gstore(r).save { "from a newer version".toByteArray() }
        val st = gstore(r)
        assertTrue(st.load() is SealedStateFile.Load.Loaded)
        assertTrue(st.setAsideLoaded())
        assertFalse(st.sealedFile.exists())
        assertEquals(1, setAside().size)
        st.save { "new".toByteArray() }
        assertEquals("the kept copy is untouched by the save", 1, setAside().size)
    }

    // ---- the 7-day copy ----------------------------------------------------------------------------

    @Test fun what_counts_as_a_sudden_shrink_and_which_copies_go() {
        // The same cases as the core's and Apple's tests.
        for ((old, new, sudden) in listOf(Triple(100_000L, 74_999L, true), Triple(100_000L, 75_000L, false), Triple(100_000L, 0L, true),
            Triple(100_000L, 200_000L, false), Triple(5_000L, 1_000L, false), Triple(5_096L, 1_000L, true), Triple(0L, 0L, false))) {
            assertEquals("$old to $new", sudden, HistoryCopies.isSuddenShrink(old, new))
        }
        val week = HistoryCopies.KEEP_SECS; val now = 10_000_000L
        assertEquals(listOf(2), HistoryCopies.toDrop(listOf(now to 5L, now - week + 1 to 5L, now - week to 5L), now))
        assertEquals("beyond three, the smallest goes", listOf(1), HistoryCopies.toDrop(listOf(now to 9L, now to 2L, now to 7L, now to 8L), now))
        assertEquals("a clock that was ahead costs nothing", emptyList<Int>(), HistoryCopies.toDrop(listOf(now + 500 to 5L), now))
    }

    @Test fun a_suddenly_smaller_save_keeps_what_was_there_for_a_week() {
        val st = gstore(MemRecord())
        val big = ByteArray(40_000) { 7 }; val small = ByteArray(9_000) { 8 }
        st.save { big }
        st.save { big + 1 }
        assertTrue("growing keeps nothing", st.copies.list().isEmpty())
        st.save { small }
        val copy = st.copies.list().single()
        assertTrue(SealedState.isSealed(copy.file.readBytes()))
        assertArrayEquals(big + 1, st.openCopy(copy))
        assertArrayEquals("nothing comes back by itself", small, (st.load() as SealedStateFile.Load.Loaded).bytes)
        st.save { small }
        assertEquals("a normal save adds none", 1, st.copies.list().size)
        st.copies.expire(copy.keptAt + HistoryCopies.KEEP_SECS - 1)
        assertEquals(1, st.copies.list().size)
        st.copies.expire(copy.keptAt + HistoryCopies.KEEP_SECS)
        assertTrue(st.copies.list().isEmpty())
    }

    @Test fun the_copy_of_a_history_from_before_sealing_is_sealed_and_starting_over_erases_all() {
        val st = gstore(MemRecord())
        val big = ByteArray(40_000) { 7 }
        st.legacyFile.writeBytes(big)
        st.save { ByteArray(9_000) { 8 } }
        assertFalse(st.legacyFile.exists())
        val copy = st.copies.list().single()
        assertTrue(SealedState.isSealed(copy.file.readBytes()))
        assertArrayEquals(big, st.openCopy(copy))
        st.setAsideLoaded()
        st.delete()
        assertEquals("only the key is left", listOf("haven_state_key.wrapped"), dir.list()!!.toList())
    }

    @Test fun a_save_that_fails_keeps_no_copy() {
        val st = gstore(MemRecord())
        st.save { ByteArray(40_000) }
        val before = st.sealedFile.readBytes()
        assertFails { st.save { throw IllegalStateException("engine gone") } }
        assertFails { st.save { ByteArray(0) } }
        assertTrue(st.copies.list().isEmpty())
        assertArrayEquals(before, st.sealedFile.readBytes())
    }

    @Test fun an_empty_engine_state_is_never_saved() {
        val r = MemRecord()
        val st = gstore(r)
        st.save { "history".toByteArray() }
        assertFails { st.save { ByteArray(0) } }
        assertArrayEquals("history".toByteArray(), (gstore(r).load() as SealedStateFile.Load.Loaded).bytes)
    }

    @Test fun savers_at_the_same_moment_leave_a_file_that_loads() {
        val r = MemRecord()
        val st = gstore(r)
        (1..8).map { n -> Thread { repeat(20) { st.save { "state $n".toByteArray() } } } }
            .onEach { it.start() }.forEach { it.join() }
        assertTrue(gstore(r).load() is SealedStateFile.Load.Loaded)
        assertEquals(160L, r.gen)
    }

    @Test fun plaintext_dropped_in_after_sealing_is_refused_but_a_first_migration_works() {
        val r = MemRecord()
        val st = gstore(r)
        st.legacyFile.writeBytes(legacyBytes)
        assertTrue((st.load() as SealedStateFile.Load.Loaded).fromLegacy)   // never sealed: migrate
        st.save { legacyBytes }
        st.sealedFile.delete()
        st.legacyFile.writeBytes("{\"evil\":1}".toByteArray())
        val again = gstore(r)
        assertNull("nothing of it is handed over", (again.load() as SealedStateFile.Load.Missing).earlier)
        assertFalse(again.legacyFile.exists())
        assertEquals(1, setAside().size)
    }
}

package com.blaineam.haven.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The resume decision for a chunked media upload. Two things are being locked down here, and they
 * fail in very different ways:
 *
 *  * the WINDOW LAYOUT must stay byte-identical to iOS/desktop, or the three platforms slice the same
 *    sealed blob differently and can't read each other's chunks;
 *  * the TRUST rule must never let windows from two different seals be spliced together. That failure
 *    is silent — the blob reassembles to exactly the right length and decrypts to nothing — and
 *    because the key is content-addressed and write-once, the corruption is permanent. A test that
 *    only checked "already-stored windows get skipped" would pass on the broken version, because the
 *    broken version skips MORE.
 */
class MediaUploadPlanTest {

    private val chunk = MediaUploadPlan.CHUNK_BYTES

    // ---- Window layout -----------------------------------------------------------------------

    @Test fun windows_cover_the_blob_exactly_with_a_short_tail() {
        val size = chunk * 3 + 12345
        val w = MediaUploadPlan.windows(size)
        assertEquals(4, w.size)
        assertEquals(0, w.first().first)
        assertEquals(size, w.last().second)
        // Contiguous, no gaps or overlaps — a hole here is a corrupt blob on the far side.
        for (i in 1 until w.size) assertEquals(w[i - 1].second, w[i].first)
        assertEquals(12345, w.last().second - w.last().first)
    }

    @Test fun an_exact_multiple_produces_no_empty_trailing_window() {
        assertEquals(2, MediaUploadPlan.windows(chunk * 2).size)
    }

    @Test fun an_empty_blob_produces_no_windows() {
        assertEquals(0, MediaUploadPlan.windows(0).size)
    }

    // ---- Which windows get skipped -------------------------------------------------------------

    @Test fun the_leading_run_already_stored_is_skipped() {
        assertEquals(3, MediaUploadPlan.skipCount(listOf(true, true, true, false)))
    }

    @Test fun nothing_stored_means_nothing_skipped() {
        assertEquals(0, MediaUploadPlan.skipCount(listOf(false)))
    }

    @Test fun a_gap_stops_the_skip_rather_than_jumping_it() {
        // Progress is a prefix by construction (windows are written in order, and the loop breaks at
        // the first failure). A hole means that invariant did not hold, so re-send from the hole —
        // skipping past it would leave a window that never gets written.
        assertEquals(2, MediaUploadPlan.skipCount(listOf(true, true, false, true, true)))
    }

    // ---- The seal-stability guard --------------------------------------------------------------

    @Test fun windows_we_wrote_from_these_bytes_may_be_skipped() {
        val fp = MediaUploadPlan.sealFingerprint(ByteArray(64) { it.toByte() })
        assertEquals(20, MediaUploadPlan.trustedPrefix(force = false, recordedFp = fp, currentFp = fp,
            recordedWindows = 20, total = 75))
    }

    @Test fun a_reseal_of_the_SAME_LENGTH_must_not_be_resumed_across() {
        // The trap: sealing carries a fresh nonce, so re-sealing the same plaintext to the same
        // recipients produces bytes that DIFFER while the length matches exactly. Resuming across that
        // boundary yields a blob of precisely the right size that decrypts to nothing.
        val first = ByteArray(1024) { 7 }
        val resealed = ByteArray(1024) { 7 }.also { it[0] = 9 }   // same length, different bytes
        assertEquals(first.size, resealed.size)
        val a = MediaUploadPlan.sealFingerprint(first)
        val b = MediaUploadPlan.sealFingerprint(resealed)
        assertNotEquals("a same-length re-seal must not fingerprint the same", a, b)
        assertEquals(0, MediaUploadPlan.trustedPrefix(force = false, recordedFp = a, currentFp = b,
            recordedWindows = 40, total = 75))
    }

    @Test fun a_destination_we_have_never_uploaded_to_gets_everything() {
        // Covers the first attempt AND the case that a probe alone would get wrong: ANOTHER device of
        // this account uploaded the same ref. Same plaintext, same ref, a completely different seal —
        // its windows all probe present, and trusting them would splice two seals together.
        val fp = MediaUploadPlan.sealFingerprint(ByteArray(8))
        assertEquals(0, MediaUploadPlan.trustedPrefix(force = false, recordedFp = null, currentFp = fp,
            recordedWindows = 0, total = 75))
    }

    @Test fun trust_never_exceeds_the_windows_that_exist() {
        // A record left over from a LARGER earlier blob must not authorise skipping past the end.
        val fp = MediaUploadPlan.sealFingerprint(ByteArray(8))
        assertEquals(3, MediaUploadPlan.trustedPrefix(force = false, recordedFp = fp, currentFp = fp,
            recordedWindows = 900, total = 3))
        assertEquals(0, MediaUploadPlan.trustedPrefix(force = false, recordedFp = fp, currentFp = fp,
            recordedWindows = -1, total = 3))
    }

    @Test fun the_recovery_overwrite_never_resumes() {
        // `force` exists to REPLACE what a destination is holding (the 1.0.7 frozen-blob repair).
        // Skipping windows it already has would leave exactly the bytes we came to overwrite.
        val fp = MediaUploadPlan.sealFingerprint(ByteArray(8))
        assertEquals(0, MediaUploadPlan.trustedPrefix(force = true, recordedFp = fp, currentFp = fp,
            recordedWindows = 40, total = 75))
    }

    // ---- parts that fit the connection (Dec 30, 2026) ----------------------------------------------

    /** A relay behind two bars of 5G, on a clock of its own. [rate] in bytes a second, every [breaks]th part breaks off. */
    private class TwoBars(val rate: Double, val breaks: Int = Int.MAX_VALUE) {
        var clock = 0.0; var n = 0; var goneAfter = Int.MAX_VALUE; var lostAnswer = -1
        val there = java.util.TreeMap<Int, ByteArray>()
        val puts = ArrayList<Triple<Int, Int, Boolean>>()
        var speed = UploadParts(); var rec: PartRecord? = null
        fun put(i: Int, d: ByteArray): Result<Unit> {
            if (++n > goneAfter) return Result.failure(java.io.IOException("gone"))
            val needs = d.size / rate
            val cut = n % breaks == 0 || needs > UploadParts.limit(d.size)
            clock += minOf(needs, UploadParts.limit(d.size))
            puts += Triple(i, d.size, !cut)
            if (cut) return Result.failure(java.io.IOException("dropped"))
            there[i] = d
            return if (n == lostAnswer) Result.failure(java.io.IOException("no answer")) else Result.success(Unit)
        }
        fun send(blob: ByteArray): Result<List<Int>> = kotlinx.coroutines.runBlocking {
            MediaPartsUpload.send(blob.size, "fp", false, rec, speed = { speed }, learned = { speed = it },
                exists = { there.containsKey(it) }, put = { i, from, to -> put(i, blob.copyOfRange(from, to)) }, connection = { true },
                record = { rec = PartRecord.decode(it.encode())!! }, now = { clock }, nap = {})
        }
        fun joined(): ByteArray = java.io.ByteArrayOutputStream().also { o -> there.values.forEach(o::write) }.toByteArray()
    }
    private fun video(n: Int) = ByteArray(n) { ((it * 31L + it / 977) % 251).toByte() }

    /** 95 MB over 60 KB/s, one part in seven lost: all of it gets there, once, whatever it takes. */
    @Test fun a_two_minute_video_gets_there_over_two_bars() {
        val net = TwoBars(60_000.0, 7); val blob = video(95 shl 20)
        var r = net.send(blob); var tries = 1
        while (r.isFailure && tries < 50) { r = net.send(blob); tries++ }
        assertArrayEquals(blob, net.joined())
        assertEquals(blob.size, r.getOrThrow().sum())
        assertEquals("no part twice", r.getOrThrow().size, net.puts.count { it.third })
        assertTrue("${net.clock}", net.clock < 1.6 * blob.size / 60_000)
    }

    /** What was wrong: a part of 8 MB is never through in time at 60 KB/s. */
    @Test fun an_eight_megabyte_part_never_makes_it_over_two_bars() {
        val net = TwoBars(60_000.0); val part = ByteArray(chunk)
        repeat(300) { assertTrue(net.put(0, part).isFailure) }
        assertTrue(net.clock > 7 * 3600)
    }

    @Test fun a_fast_connection_still_gets_large_parts() {
        assertEquals(listOf(1, 4, 8, 8, 8, 8, 3), TwoBars(5e6).send(video(40 shl 20)).getOrThrow().map { it shr 20 })
    }

    /** The connection goes and Haven is closed: it goes on where it was, also when an answer was lost. */
    @Test fun it_goes_on_where_it_was_and_a_part_whose_answer_was_lost_goes_as_it_was_cut() {
        val net = TwoBars(100_000.0); val blob = video(20 shl 20)
        net.lostAnswer = 3; net.goneAfter = 3
        assertTrue(net.send(blob).isFailure)
        val had = net.rec!!
        assertEquals(2, had.sizes.size)
        net.goneAfter = Int.MAX_VALUE
        net.speed = UploadParts().failed(1 shl 20, 60.0)   // after a restart, and it would cut smaller now
        assertTrue(net.speed.size < had.sending!!)
        assertEquals(had.sizes + had.sending!!, net.send(blob).getOrThrow().take(3))
        assertArrayEquals(blob, net.joined())
        assertEquals("what was there stayed there", 2, net.puts.count { it.first < 2 })
    }

    @Test fun a_photo_goes_in_one_unless_the_connection_is_known_to_be_too_slow() {
        var p = UploadParts()
        assertTrue(p.asOne(7_000_000)); assertFalse(p.asOne(9_000_000))
        p = p.landed(300_000, 0.8)
        assertTrue("a short wait for the answer is no slow connection", p.asOne(7_000_000))
        p = p.failed(7_000_000, 83.0)
        assertFalse(p.asOne(7_000_000)); assertTrue(p.asOne(300_000))
        repeat(9) { p = p.failed(p.size, 0.1) }
        assertEquals(UploadParts.SMALLEST, p.size)
        repeat(5) { p = p.landed(p.size, 0.1) }
        assertEquals(UploadParts.LARGEST, p.size)
    }

    @Test fun a_record_knows_how_each_part_was_cut_and_older_ones_are_read() {
        val r = PartRecord("ab", listOf(1 shl 20, 4 shl 20, 4 shl 20), 300_000)
        assertEquals(r, PartRecord.decode(r.encode()))
        assertEquals(PartRecord("ab"), PartRecord.decode(PartRecord("ab").encode()))
        assertEquals(listOf(chunk, chunk), PartRecord.decode("ab:2")!!.sizes)
        for (bad in listOf("", "ab", ":3", "ab:x", "ab:2;5*1;0", "ab:1;5*9999999999;0", "ab:1;0*1;0", "ab:1;5*1", "ab:999999999"))
            assertNull(bad, PartRecord.decode(bad))
    }
}

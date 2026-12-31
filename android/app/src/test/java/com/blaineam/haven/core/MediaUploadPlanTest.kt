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
 *  * the PARTS must fit the connection, or a video never gets to a relay over a slow one;
 *  * the TRUST rule must never let windows from two different seals be spliced together. That failure
 *    is silent — the blob reassembles to exactly the right length and decrypts to nothing — and
 *    because the key is content-addressed and write-once, the corruption is permanent. A test that
 *    only checked "already-stored windows get skipped" would pass on the broken version, because the
 *    broken version skips MORE.
 */
class MediaUploadPlanTest {

    private val chunk = MediaUploadPlan.CHUNK_BYTES

    // ---- The seal-stability guard --------------------------------------------------------------

    /** Only what WE wrote there from THESE bytes may be skipped. Another device's upload of the same file probes present part
     *  for part, and a new seal of the same length differs in every byte. */
    @Test fun only_our_own_parts_of_these_bytes_are_trusted() {
        val a = MediaUploadPlan.sealFingerprint(ByteArray(1024) { 7 }); val b = MediaUploadPlan.sealFingerprint(ByteArray(1024) { 9 })
        assertNotEquals(a, b)
        val rec = PartRecord(a, listOf(400, 400), 200)
        assertEquals(rec, MediaUploadPlan.trusted(false, rec, a, 1024))
        assertNull("another seal", MediaUploadPlan.trusted(false, rec, b, 1024))
        assertNull("the recovery overwrites", MediaUploadPlan.trusted(true, rec, a, 1024))
        assertNull("never sent there by us", MediaUploadPlan.trusted(false, null, a, 1024))
        assertNull("of a larger file", MediaUploadPlan.trusted(false, rec, a, 700))
        assertNull(MediaUploadPlan.trusted(false, rec.copy(fp = ""), "", 1024))
    }

    /** A part in the middle is gone from the relay: from there on everything goes again. */
    @Test fun a_gap_is_filled_and_never_jumped() {
        val net = TwoBars(5e6); val blob = video(20 shl 20)
        val sizes = net.send(blob).getOrThrow()
        net.rec = PartRecord("fp", sizes); net.there.remove(1); net.puts.clear()
        assertTrue(net.send(blob).isSuccess)
        assertArrayEquals(blob, net.joined())
        assertEquals(1, net.puts.first().first)
    }

    // ---- parts that fit the connection (Dec 30, 2026) ----------------------------------------------

    /** A relay behind two bars of 5G, on a clock of its own. [rate] in bytes a second, every [breaks]th part breaks off. */
    private class TwoBars(val rate: Double, val breaks: Int = Int.MAX_VALUE) {
        var clock = 0.0; var n = 0; var goneAfter = Int.MAX_VALUE; var lostAnswer = -1
        val there = java.util.TreeMap<Int, ByteArray>()
        val puts = ArrayList<Triple<Int, Int, Boolean>>()
        var speed = UploadParts(); var rec: PartRecord? = null; var layout = emptyList<Int>()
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
            MediaPartsUpload.send(blob.size, "fp", false, rec, layout = layout, speed = { speed }, learned = { speed = it },
                exists = { there.containsKey(it) }, put = { i, from, to -> put(i, blob.copyOfRange(from, to)) }, connection = { true },
                record = { rec = PartRecord.decode(it.encode())!! }, now = { clock }, nap = {})
        }
        fun joined() = java.nio.ByteBuffer.allocate(there.values.sumOf { it.size }).also { o -> there.values.forEach(o::put) }.array()!!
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

    /** A relay lost a part, and a copy of the others is with a second relay: it is cut again as it was, so that they join.
     *  Unless parts like that never get there. */
    @Test fun a_copy_that_is_there_is_mended_the_way_it_was_cut() {
        val cut = listOf(8 shl 20, 8 shl 20, 4 shl 20); val blob = video(20 shl 20)
        assertEquals(cut, TwoBars(5e6).also { it.layout = cut }.send(blob).getOrThrow())
        val slow = TwoBars(60_000.0).also { it.layout = cut }
        assertTrue(slow.send(blob).getOrThrow().size > 10)
        assertArrayEquals(blob, slow.joined())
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

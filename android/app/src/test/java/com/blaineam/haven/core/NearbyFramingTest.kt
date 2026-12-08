package com.blaineam.haven.core

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Nearby: fragments (including hostile ones), endpoint-to-account matching, the serve and patience
 *  rules, and the order a held post reaches a friend who is right here. */
class NearbyFramingTest {
    private fun frame(n: Int, seed: Int = 1) = ByteArray(n) { (it * 31 + seed).toByte() }

    private fun raw(id: Long, index: Int, count: Int, data: ByteArray): ByteArray =
        ByteBuffer.allocate(NearbyFragments.HEADER_BYTES + data.size)
            .put(byteArrayOf(0xF7.toByte(), 'H'.code.toByte(), 'V'.code.toByte(), 1))
            .putLong(id).putShort(index.toShort()).putShort(count.toShort()).put(data).array()

    // ---- split and rebuild ----------------------------------------------------------------------

    @Test fun a_big_frame_is_split_under_the_limit_and_rebuilt_exactly() {
        val big = frame(200_000)
        val parts = NearbyFragments.split(big, 7)!!
        assertTrue(parts.size > 1 && parts.all { it.size <= NearbyFragments.FRAGMENT_BYTES })
        val r = NearbyReassembler()
        for (p in parts.dropLast(1)) assertNull(r.accept("a", p))
        assertArrayEquals(big, r.accept("a", parts.last()))
        assertEquals(0, r.bufferedBytes)
    }

    @Test fun a_whole_frame_passes_straight_through() {
        val small = byteArrayOf(Wire.EVENT.toByte(), 1, 2, 3)
        assertArrayEquals(small, NearbyReassembler().accept("a", small))
        assertNull(NearbyFragments.split(small, 1))
    }

    @Test fun the_fragment_marker_is_no_haven_frame_type() {
        // What a build without fragments does with one: reads an unknown first byte and drops it.
        val first = NearbyFragments.split(frame(100_000), 1)!!.first()[0].toInt() and 0xFF
        assertEquals(0xF7, first)
    }

    @Test fun out_of_order_and_interleaved_endpoints_rebuild_their_own_frames() {
        val a = frame(90_000, 1); val b = frame(90_000, 2)
        val pa = NearbyFragments.split(a, 5)!!; val pb = NearbyFragments.split(b, 5)!!   // same message id
        val r = NearbyReassembler()
        val out = HashMap<String, ByteArray>()
        for (i in pa.indices.reversed()) {
            r.accept("a", pa[i])?.let { out["a"] = it }
            r.accept("b", pb[i])?.let { out["b"] = it }
        }
        assertArrayEquals(a, out["a"]); assertArrayEquals(b, out["b"])
    }

    @Test fun a_truncated_or_nonsense_header_is_refused() {
        val r = NearbyReassembler()
        val good = raw(1, 0, 2, byteArrayOf(1))
        for (n in 4..NearbyFragments.HEADER_BYTES) assertNull(r.accept("a", good.copyOf(n)))
        assertNull("one fragment is not a fragmented frame", r.accept("a", raw(1, 0, 1, byteArrayOf(1))))
        assertNull(r.accept("a", raw(1, 0, 0, byteArrayOf(1))))
        assertNull(r.accept("a", raw(1, 2, 2, byteArrayOf(1))))
        assertNull(r.accept("a", raw(1, 0xFFFF, 0xFFFF, byteArrayOf(1))))
        assertNull(r.accept("a", raw(1, 0, NearbyFragments.MAX_FRAGMENTS + 1, byteArrayOf(1))))
        assertEquals(0, r.bufferedBytes)
    }

    @Test fun an_oversize_fragment_or_frame_is_refused() {
        val r = NearbyReassembler()
        assertNull(r.accept("a", raw(1, 0, 2, ByteArray(NearbyFragments.DATA_BYTES + 1))))
        assertNull(NearbyFragments.split(ByteArray(NearbyFragments.MAX_FRAME_BYTES + 1), 1))
        // Every fragment full: the declared count allows a few bytes more than the cap, which is refused.
        var out: ByteArray? = null
        for (i in 0 until NearbyFragments.MAX_FRAGMENTS) {
            out = r.accept("a", raw(2, i, NearbyFragments.MAX_FRAGMENTS, ByteArray(NearbyFragments.DATA_BYTES))) ?: out
        }
        assertNull(out)
        assertEquals(0, r.bufferedBytes)
    }

    @Test fun a_changed_count_or_a_repeated_index_cannot_corrupt_a_frame() {
        val r = NearbyReassembler()
        assertNull(r.accept("a", raw(1, 0, 3, byteArrayOf(1))))
        assertNull(r.accept("a", raw(1, 0, 3, byteArrayOf(9))))   // repeat ignored
        assertNull(r.accept("a", raw(1, 1, 3, byteArrayOf(2))))
        assertArrayEquals(byteArrayOf(1, 2, 3), r.accept("a", raw(1, 2, 3, byteArrayOf(3))))
        assertNull(r.accept("a", raw(2, 0, 3, byteArrayOf(1))))
        assertNull(r.accept("a", raw(2, 1, 2, byteArrayOf(2))))   // a different count: dropped
        assertEquals(0, r.bufferedBytes)
    }

    @Test fun a_frame_that_rebuilds_into_a_fragment_is_refused() {
        val inner = raw(9, 0, 2, byteArrayOf(1))
        val r = NearbyReassembler()
        r.accept("a", raw(1, 0, 2, inner.copyOf(10)))
        assertNull(r.accept("a", raw(1, 1, 2, inner.copyOfRange(10, inner.size))))
    }

    @Test fun partial_frames_are_capped_in_number_and_size_and_dropped_on_disconnect() {
        val r = NearbyReassembler(maxPartialsPerEndpoint = 3, maxBytesPerEndpoint = 250, maxBytesTotal = 400)
        for (id in 1L..50L) r.accept("a", raw(id, 0, 2, ByteArray(60)))
        assertEquals(180, r.bufferedBytes)
        assertNull("the oldest were evicted", r.accept("a", raw(1, 1, 2, ByteArray(1))))
        for (id in 1L..50L) r.accept("b", raw(id, 0, 2, ByteArray(100)))
        assertTrue(r.bufferedBytes <= 400)
        for (e in 0 until 40) r.accept("e$e", raw(1, 0, 2, ByteArray(100)))
        assertTrue(r.bufferedBytes <= 400)
        r.clear(); assertEquals(0, r.bufferedBytes)
        r.accept("a", raw(1, 0, 2, ByteArray(60)))
        r.drop("a"); assertEquals(0, r.bufferedBytes)
        assertNull("its other half went with the link", r.accept("a", raw(1, 1, 2, ByteArray(1))))
    }

    // ---- who an endpoint is ---------------------------------------------------------------------

    @Test fun an_endpoint_matches_the_account_it_names_and_no_other() {
        val acct = "0123456789ab" + "cd".repeat(26)
        assertTrue(NearbyPeerNames.matches("0123456789ab:fedcba987654", acct))
        assertTrue(NearbyPeerNames.matches("0123456789AB:", acct))
        assertFalse(NearbyPeerNames.matches("0123456789ac:fedcba987654", acct))
        assertFalse(NearbyPeerNames.matches("0123456789a:fedcba987654", acct))
        assertFalse(NearbyPeerNames.matches("0123456789abcd:x", acct))
        assertFalse(NearbyPeerNames.matches("0123456789ab", acct))
        assertFalse(NearbyPeerNames.matches("", acct))
        assertFalse(NearbyPeerNames.matches(":", ""))
    }

    @Test fun only_connected_endpoints_of_the_account_are_routed_to() {
        val a = "a".repeat(64); val b = "b".repeat(64)
        val n = NearbyPeerNames()
        n.put("1", a.take(12) + ":dev1"); n.put("2", b.take(12) + ":dev2"); n.put("3", a.take(12) + ":dev3")
        assertEquals(listOf("1"), n.endpointsFor(a, listOf("1", "2")))
        n.remove("1")
        assertEquals(listOf("3"), n.endpointsFor(a, listOf("1", "2", "3")))
    }

    // ---- serving and patience -------------------------------------------------------------------

    private fun ask(nearby: Boolean, own: Boolean = false) = HeavyWorkPolicy.ServeRequest(
        isOwnDevice = own, onRelay = true, uploadPending = true, circleHasRelay = true,
        hintsAlreadySent = 0, requesterNearby = nearby)

    @Test fun a_friend_nearby_is_streamed_at_once_even_from_a_warm_phone() {
        val warm = HeavyWorkPolicy.Conditions(heat = HeavyWorkPolicy.Heat.FAIR)
        assertEquals(HeavyWorkPolicy.ServeDecision.Stream, HeavyWorkPolicy.decideServe(ask(true), warm))
        assertEquals(HeavyWorkPolicy.ServeDecision.HintRelay, HeavyWorkPolicy.decideServe(ask(false), warm))
        assertTrue(warm.nearbyServingAllowed)
    }

    @Test fun a_call_serious_heat_or_battery_saver_still_stops_nearby_serving() {
        for (c in listOf(HeavyWorkPolicy.Conditions(havenCall = true), HeavyWorkPolicy.Conditions(systemCall = true),
            HeavyWorkPolicy.Conditions(heat = HeavyWorkPolicy.Heat.SERIOUS),
            HeavyWorkPolicy.Conditions(heat = HeavyWorkPolicy.Heat.CRITICAL), HeavyWorkPolicy.Conditions(powerSave = true))) {
            assertTrue(HeavyWorkPolicy.decideServe(ask(true), c) is HeavyWorkPolicy.ServeDecision.Decline)
            assertFalse(c.nearbyServingAllowed)
        }
    }

    @Test fun nearby_changes_nothing_for_my_own_pending_upload() {
        assertEquals(HeavyWorkPolicy.ServeDecision.HintWhenUploaded,
            HeavyWorkPolicy.decideServe(ask(true, own = true), HeavyWorkPolicy.Conditions()))
    }

    @Test fun there_is_no_relay_patience_when_the_holder_is_nearby() {
        val cool = HeavyWorkPolicy.Conditions()
        fun may(nearby: Boolean, c: HeavyWorkPolicy.Conditions) = HeavyWorkPolicy.mayDirectAskAfterRelayMiss(
            small = false, circleHasRelay = true, ageMs = 1_000, userInitiated = false, c = c, holderNearby = nearby)
        assertFalse(may(false, cool))
        assertTrue(may(true, cool))
        assertFalse(may(true, HeavyWorkPolicy.Conditions(powerSave = true)))
    }

    // ---- giving a held post to a friend who is here ---------------------------------------------

    private val head = byteArrayOf(1); private val post = byteArrayOf(2)

    private fun give(log: MutableList<String>, failAt: String? = null, missing: Set<String> = emptySet(),
                     held: () -> Boolean = { true }) = runBlocking {
        HeldNearby.send(listOf("img_p", "vid_a", "img_gone"), listOf("vid_a"),
            hasMedia = { it !in missing },
            sendMedia = { log += it; it != failAt },
            stillHeld = held, heads = { listOf(head) }, post = post,
            sendEnvelope = { val n = if (it === head) "head" else "post"; log += n; n != failAt })
    }

    @Test fun all_the_media_goes_first_then_the_keys_then_the_post() {
        val log = ArrayList<String>()
        assertTrue(give(log, missing = setOf("img_gone")))
        assertEquals(listOf("img_p", "vid_a", "head", "post"), log)
    }

    @Test fun an_interrupted_transfer_never_sends_the_post() {
        for (failAt in listOf("img_p", "vid_a", "head")) {
            val log = ArrayList<String>()
            assertFalse(give(log, failAt = failAt))
            assertFalse(log.contains("post"))
            assertEquals(failAt, log.last())
        }
    }

    @Test fun without_the_video_nothing_is_sent_at_all() {
        val log = ArrayList<String>()
        assertFalse(give(log, missing = setOf("vid_a")))
        assertTrue(log.isEmpty())
    }

    @Test fun a_post_taken_back_mid_transfer_is_not_sent() {
        val log = ArrayList<String>()
        assertFalse(give(log, held = { "vid_a" !in log }))
        assertFalse(log.contains("post") || log.contains("head"))
    }

    @Test fun each_friend_is_sent_a_post_once_unless_the_attempt_failed() {
        val l = HeldNearby.Ledger()
        assertTrue(l.claim("e", "pat")); assertFalse(l.claim("e", "pat")); assertTrue(l.claim("e", "sam"))
        l.release("e", "pat")
        assertTrue(l.claim("e", "pat"))
    }

    @Test fun the_advertised_beacon_hides_the_account_and_still_routes() {
        val acct = "0123456789abcdef".repeat(4)
        val a = NearbyPeerNames.beaconName(acct, byteArrayOf(1, 2, 3, 4))
        val b = NearbyPeerNames.beaconName(acct, byteArrayOf(9, 9, 9, 9))
        assertFalse(a.contains(acct.take(12)))
        assertTrue(a != b)
        assertTrue(NearbyPeerNames.matches(a, acct))
        assertTrue(NearbyPeerNames.matches(b, acct.uppercase()))
        assertFalse(NearbyPeerNames.matches(a, "f".repeat(64)))
        assertFalse(NearbyPeerNames.matches("t1:01020304:000000000000", acct))
        assertFalse(NearbyPeerNames.matches("t1:0102:zz", acct))
    }
}

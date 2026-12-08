package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LegacyLinkTest {
    private val seed = ByteArray(32) { it.toByte() }
    private val bundle = "bundle-bytes".toByteArray()
    private val dev = "ab".repeat(32)
    private val now = 1_700_000_000L
    private val nodeHexOf: (ByteArray) -> String = { dev }

    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }

    @Test fun the_mac_matches_the_core_known_answer() {
        val m = LegacyLink.mac(seed, now, bundle, "Pixel".toByteArray(), dev.toByteArray())
        assertEquals("e0e452aa3015045e8362cfc9a5fd1543d9131198f9efbe7b82adccaf207b4662", hex(m))
    }

    @Test fun the_cross_platform_vector_matches_mac_and_body_layout() {
        val vSeed = ByteArray(32) { it.toByte() }
        val vBundle = ByteArray(96) { ((it * 7) and 0xff).toByte() }
        val vName = "Laptop"
        val vHex = hex(vBundle.copyOfRange(0, 32))
        val ts = 1_800_000_000L
        val expected = "b5e04ddb1bc2eb1e0f996144efefb03dc7756c28fe0acbaedc5f47bb6ceb6388"
        assertEquals(expected, hex(LegacyLink.mac(vSeed, ts, vBundle, vName.toByteArray(), vHex.toByteArray())))
        val body = LegacyLink.buildRequest(vSeed, ts, vBundle, vName, vHex)
        val want = java.io.ByteArrayOutputStream()
        val tsB = java.nio.ByteBuffer.allocate(8).putLong(ts).array()
        for (f in listOf(vBundle, vName.toByteArray(), vHex.toByteArray(), tsB, expected.chunked(2).map { it.toInt(16).toByte() }.toByteArray())) {
            want.write(f.size and 0xff); want.write((f.size ushr 8) and 0xff); want.write(f)
        }
        assertEquals(hex(want.toByteArray()), hex(body))
    }

    @Test fun a_request_made_with_the_seed_verifies() {
        val p = LegacyLink.buildRequest(seed, now, bundle, "Pixel", dev)
        val r = LegacyLink.verify(p, seed, now + 5, "cd".repeat(32), nodeHexOf)
        assertNotNull(r); assertEquals("Pixel", r!!.name); assertEquals(dev, r.deviceHex)
    }

    @Test fun a_stranger_stale_future_or_old_shape_request_is_refused() {
        val mine = "cd".repeat(32)
        val good = LegacyLink.buildRequest(seed, now, bundle, "Pixel", dev)
        assertNull("wrong seed", LegacyLink.verify(LegacyLink.buildRequest(ByteArray(32) { 9 }, now, bundle, "Pixel", dev), seed, now, mine, nodeHexOf))
        assertNull("stale", LegacyLink.verify(good, seed, now + LegacyLink.TTL_SECS + 1, mine, nodeHexOf))
        assertNull("future", LegacyLink.verify(LegacyLink.buildRequest(seed, now + 3600, bundle, "Pixel", dev), seed, now, mine, nodeHexOf))
        assertNull("own id", LegacyLink.verify(good, seed, now, dev, nodeHexOf))
        assertNull("id not the bundle's", LegacyLink.verify(good, seed, now, mine) { "ef".repeat(32) })
        val old = ArrayList<Byte>().also {
            Wire.lpAppend(it, bundle); Wire.lpAppend(it, "Pixel".toByteArray()); Wire.lpAppend(it, dev.toByteArray())
        }.toByteArray()
        assertNull("three-field request", LegacyLink.verify(old, seed, now, mine, nodeHexOf))
        assertNull("garbage", LegacyLink.verify(ByteArray(3), seed, now, mine, nodeHexOf))
        val tampered = good.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        assertNull("flipped mac bit", LegacyLink.verify(tampered, seed, now, mine, nodeHexOf))
    }

    @Test fun a_grant_is_stored_only_for_a_recent_ask() {
        assertFalse(LegacyLink.grantWasAskedFor(0, now))
        assertTrue(LegacyLink.grantWasAskedFor(now - 10, now))
        assertFalse(LegacyLink.grantWasAskedFor(now - LegacyLink.TTL_SECS - 1, now))
    }
}

package com.blaineam.haven.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Relayed call media is sealed between the peers: the relay sees ciphertext and cannot alter or replay it. */
class HairpinSealTest {
    private val a = "a".repeat(64)
    private val b = "b".repeat(64)
    private val halfA = ByteArray(32) { 1 }
    private val halfB = ByteArray(32) { 2 }
    private val header = byteArrayOf(1, 0, 1, 0, 0, 0, 0)

    private fun key(from: String, to: String, mine: String, sid: String = "session-1") =
        HairpinSeal.key(from, to, sid, mine, if (mine == a) halfA else halfB, if (mine == a) b else a, if (mine == a) halfB else halfA)

    private fun hex(s: String) = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    @Test fun knownAnswerSharedWithAppleAndDesktop() {
        assertEquals("648edb9223fd7dd01519b8b829653d05341195f51291940c88a36fdd38a806c4",
            key(a, b, a).joinToString("") { "%02x".format(it) })
        val wire = hex("01000100000000" + "0000000000000001" + "52beaff7f8b60ca339a0f08af6a3f3088431077658")
        val out = HairpinSeal.Opener(key(a, b, b)).open(wire)
        assertNotNull(out)
        assertEquals("voice", String(out!!.second))
    }

    @Test fun bothEndsAgreeAndDirectionsDiffer() {
        assertArrayEquals(key(a, b, a), key(a, b, b))
        assertTrue(!key(a, b, a).contentEquals(key(b, a, a)))
    }

    @Test fun roundTripHidesThePayload() {
        val secret = "a voice frame, in the clear".toByteArray()
        val wire = HairpinSeal.Sealer(key(a, b, a)).seal(header, secret)
        assertTrue(String(wire, Charsets.ISO_8859_1).indexOf(String(secret)) < 0)
        assertEquals(7 + 8 + secret.size + 16, wire.size)
        val out = HairpinSeal.Opener(key(a, b, b)).open(wire)!!
        assertArrayEquals(secret, out.second)
        assertArrayEquals(header, out.first)
    }

    @Test fun alteredReplayedReflectedAndPlainFramesAreRefused() {
        val sealer = HairpinSeal.Sealer(key(a, b, a))
        val f1 = sealer.seal(header, ByteArray(40) { 9 })
        val f2 = sealer.seal(header, byteArrayOf(2))
        for (i in listOf(0, 3, 8, 20, f1.size - 1)) {
            val bad = f1.clone(); bad[i] = (bad[i].toInt() xor 1).toByte()
            assertNull("byte $i", HairpinSeal.Opener(key(a, b, b)).open(bad))
        }
        val opener = HairpinSeal.Opener(key(a, b, b))
        assertNotNull(opener.open(f2)); assertNull(opener.open(f2)); assertNull(opener.open(f1))
        assertNull(HairpinSeal.Opener(key(b, a, b)).open(f1))
        assertNull(HairpinSeal.Opener(key(a, b, b, "other")).open(f1))
        assertNull(HairpinSeal.Opener(key(a, b, b)).open(header + ByteArray(640)))
    }

    @Test fun sdpCarriesTheKeyHalfAndOldPeersCarryNone() {
        val half = HairpinSeal.randomHalf()
        val with = CallSignal.encodeSdp("offer", "v=0", half)
        assertEquals("offer", CallSignal.decodeSdp(with)!!.type)
        assertArrayEquals(half, CallSignal.hairpinHalf(with))
        assertNull(CallSignal.hairpinHalf(CallSignal.encodeSdp("answer", "v=0")))
    }

    private fun counterOf(wire: ByteArray) = wire.copyOfRange(7, 15).fold(0L) { acc, x -> (acc shl 8) or (x.toLong() and 0xFF) }

    @Test fun keyStoreKeepsCountersAcrossReactivation() {
        val store = HairpinSeal.KeyStore()
        assertTrue(!store.install(b, "session-1", a, halfA, halfB))
        assertEquals(1L, counterOf(store.sealer(b)!!.seal(header, byteArrayOf(1))))
        assertEquals(2L, counterOf(store.sealer(b)!!.seal(header, byteArrayOf(2))))
        // Relay socket re-open / peer re-offer / relay-direct-relay: activation runs again, same key.
        assertTrue(store.install(b, "session-1", a, halfA, halfB))
        assertEquals(3L, counterOf(store.sealer(b)!!.seal(header, byteArrayOf(3))), "the counter keeps rising")
        val f1 = HairpinSeal.Sealer(key(b, a, a)).seal(header, byteArrayOf(9))
        assertNotNull(store.opener(b)!!.open(f1))
        store.install(b, "session-1", a, halfA, halfB)
        assertNull(store.opener(b)!!.open(f1), "a replay after the re-open is refused")
    }

    @Test fun keyStoreRebuildsOnlyWhenTheKeyChanges() {
        val store = HairpinSeal.KeyStore()
        store.install(b, "session-1", a, halfA, halfB)
        store.sealer(b)!!.seal(header, byteArrayOf(1))
        val fresh = ByteArray(32) { 7 }
        assertTrue(!store.install(b, "session-1", a, fresh, halfB))
        val f = store.sealer(b)!!.seal(header, byteArrayOf(2))
        assertEquals(1L, counterOf(f))
        val peerOpener = HairpinSeal.Opener(HairpinSeal.key(a, b, "session-1", b, halfB, a, fresh))
        assertNotNull(peerOpener.open(f))
        store.clear()
        assertNull(store.sealer(b)); assertNull(store.opener(b))
    }
}

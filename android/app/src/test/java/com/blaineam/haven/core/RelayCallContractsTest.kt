package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The two contracts the relay now enforces on calls: time-limited TURN credentials and signed hairpin joins. */
class RelayCallContractsTest {
    private val now = 1_800_000_000L

    @Test fun expiryParsesTheRestShapeAndNothingElse() {
        assertEquals(1_800_003_600L, TurnCredentialPolicy.expiry("1800003600:haven"))
        for (bad in listOf("haven", "", ":haven", "1800003600:", "18x:haven", "1234567890123:haven", "1800003600:ha ven")) {
            assertNull(bad, TurnCredentialPolicy.expiry(bad))
        }
    }

    @Test fun tenMinutesOrLessMeansRefresh() {
        assertFalse(TurnCredentialPolicy.needsRefresh("${now + 601}:haven", now))
        assertTrue(TurnCredentialPolicy.needsRefresh("${now + 600}:haven", now))
        assertTrue(TurnCredentialPolicy.needsRefresh("${now - 5}:haven", now))
        assertTrue(TurnCredentialPolicy.needsRefresh("haven", now))
        assertTrue(TurnCredentialPolicy.needsRefresh(null, now))
    }

    @Test fun credentialsAreNeverUsedPastTheirExpiry() {
        assertTrue(TurnCredentialPolicy.mayUse("${now + 5}:haven", now))
        assertFalse(TurnCredentialPolicy.mayUse("$now:haven", now))
        assertFalse(TurnCredentialPolicy.mayUse("${now - 1}:haven", now))
        assertTrue("an older relay's static pair still goes through", TurnCredentialPolicy.mayUse("haven", now))
    }

    @Test fun expiredCredentialsFallBackToStunOnly() {
        val turn = setOf("turn:relay.example.org:3478")
        val expired = FabricIcePolicy.plan(emptySet(), turn, "${now - 60}:haven", "pw", now)
        assertTrue(expired.turnUrls.isEmpty() && expired.turnUser.isEmpty() && expired.turnPass.isEmpty())
        assertTrue("no Haven relay left, so public STUN is the last resort", expired.usesGoogleStun)
        val live = FabricIcePolicy.plan(emptySet(), turn, "${now + 3000}:haven", "pw", now)
        assertEquals(turn.toList(), live.turnUrls)
        assertEquals("${now + 3000}:haven", live.turnUser)
    }

    private val me = "ab".repeat(32)
    private val far = "cd".repeat(32)
    private val goodSig = "0f".repeat(64)

    @Test fun joinCarriesTimestampSignatureAndLowercaseIds() {
        var seen: Triple<String, String, Long>? = null
        val j = CallHairpin.signedJoin("s1", me.uppercase(), far.uppercase(), 1_800_000_000L) { s, r, t -> seen = Triple(s, r, t); goodSig }
        assertNotNull(j)
        assertEquals(me, j!!.getString("peer"))
        assertEquals(far, j.getString("remote"))
        assertEquals(1_800_000_000L, j.getLong("ts"))
        assertEquals(goodSig, j.getString("sig"))
        assertEquals(1, j.getInt("v"))
        assertEquals(Triple("s1", far, 1_800_000_000L), seen)
    }

    @Test fun noSignatureOrABadIdMeansNoJoin() {
        assertNull(CallHairpin.signedJoin("s", me, far, 1) { _, _, _ -> null })
        assertNull(CallHairpin.signedJoin("s", me, far, 1) { _, _, _ -> "zz" })
        assertNull(CallHairpin.signedJoin("s", me, far, 1) { _, _, _ -> goodSig.uppercase() })
        assertNull(CallHairpin.signedJoin("s", "short", far, 1) { _, _, _ -> goodSig })
        assertNull(CallHairpin.signedJoin("", me, far, 1) { _, _, _ -> goodSig })
    }
}

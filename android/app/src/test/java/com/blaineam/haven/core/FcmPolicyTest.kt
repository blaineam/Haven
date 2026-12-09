package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FcmPolicyTest {
    @Test
    fun registrationMaterialIsPrefixedSoItCannotBeReplayedAsAnotherSignature() {
        assertEquals("fcm-v1:abc", FcmPolicy.registrationMaterial("abc"))
        assertFalse(FcmPolicy.registrationMaterial("abc").startsWith("flag-v1:"))
    }

    @Test
    fun firebaseRunsOnlyWhenOptedInConfiguredAndPlayServicesExist() {
        assertTrue(FcmPolicy.shouldRun(optedIn = true, configured = true, playServices = true))
        assertFalse("off by default", FcmPolicy.shouldRun(false, true, true))
        assertFalse("no firebase values in the build", FcmPolicy.shouldRun(true, false, true))
        assertFalse("de-Googled phone must never touch Firebase", FcmPolicy.shouldRun(true, true, false))
    }

    @Test
    fun aBuildIsConfiguredOnlyWithEveryFirebaseValue() {
        assertTrue(FcmPolicy.configured("p", "a", "k", "s"))
        assertFalse(FcmPolicy.configured("", "a", "k", "s"))
        assertFalse(FcmPolicy.configured("p", " ", "k", "s"))
        assertFalse(FcmPolicy.configured("p", "a", "k", ""))
    }

    @Test
    fun onlyTheWakeFlagTriggersAPull() {
        assertTrue(FcmPolicy.isWake(mapOf("w" to "1")))
        assertFalse(FcmPolicy.isWake(emptyMap()))
        assertFalse(FcmPolicy.isWake(mapOf("w" to "0", "body" to "hi")))
        assertTrue(FcmPolicy.isCall(mapOf("w" to "1", "c" to "1")))
        assertFalse(FcmPolicy.isCall(mapOf("w" to "1")))
    }

    @Test fun unregisterMaterialIsDisjointFromRegistration() {
        assertEquals("unregister-v1:abc", FcmPolicy.unregisterMaterial("abc"))
        assertFalse(FcmPolicy.unregisterMaterial("abc").startsWith("fcm-v1:"))
        assertFalse(FcmPolicy.unregisterMaterial("abc").startsWith("flag-v1:"))
    }

    @Test fun switchingPushOffOrRevokingPermissionUnregistersARegisteredDevice() {
        assertEquals(FcmPolicy.Decision.UNREGISTER, FcmPolicy.decide(optedIn = false, configured = true, playServices = true, notificationsAllowed = true, hasRegistration = true))
        assertEquals(FcmPolicy.Decision.UNREGISTER, FcmPolicy.decide(true, true, true, notificationsAllowed = false, hasRegistration = true))
        assertEquals(FcmPolicy.Decision.UNREGISTER, FcmPolicy.decide(true, true, playServices = false, notificationsAllowed = true, hasRegistration = true))
    }

    @Test fun nothingToRemoveMeansNothingHappens() {
        assertEquals(FcmPolicy.Decision.NOTHING, FcmPolicy.decide(false, true, true, true, hasRegistration = false))
        assertEquals(FcmPolicy.Decision.NOTHING, FcmPolicy.decide(true, true, true, notificationsAllowed = false, hasRegistration = false))
    }

    @Test fun optedInAndAllowedRegisters() {
        assertEquals(FcmPolicy.Decision.REGISTER, FcmPolicy.decide(true, true, true, true, hasRegistration = false))
        assertEquals(FcmPolicy.Decision.REGISTER, FcmPolicy.decide(true, true, true, true, hasRegistration = true))
    }

    @Test fun renewalIsDueWhenNeverRegisteredOrAWeekOld() {
        val now = 2_000_000_000_000L
        val day = 24L * 3600 * 1000
        assertTrue(FcmPolicy.renewalDue(0L, now))
        assertFalse(FcmPolicy.renewalDue(now - 6 * day, now))
        assertTrue(FcmPolicy.renewalDue(now - 7 * day, now))
        assertTrue("a clock set back must not suppress renewal forever", FcmPolicy.renewalDue(now + 30 * day, now))
    }

    @Test fun removalQueueDeduplicatesAndRegisteringAgainCancels() {
        var q = FcmPolicy.queueRemoval(emptySet(), "t1")
        q = FcmPolicy.queueRemoval(q, "t1")
        assertEquals(setOf("t1"), q)
        assertEquals(setOf("t1"), FcmPolicy.queueRemoval(q, ""))
        assertEquals(emptySet<String>(), FcmPolicy.cancelRemoval(q, "t1"))
        assertEquals(setOf("t1"), FcmPolicy.cancelRemoval(q, "t2"))
    }

    @Test fun onlyDefinitiveAnswersSettleARemoval() {
        assertTrue(FcmPolicy.isSettled(200))
        assertTrue(FcmPolicy.isSettled(401))
        assertFalse("offline", FcmPolicy.isSettled(null))
        assertFalse(FcmPolicy.isSettled(503))
        assertFalse(FcmPolicy.isSettled(429))
    }
}

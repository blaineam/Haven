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
        assertFalse("401 and 404 are retried, not treated as removed", FcmPolicy.isSettled(401))
        assertFalse(FcmPolicy.isSettled(404))
        assertFalse("offline", FcmPolicy.isSettled(null))
        assertFalse(FcmPolicy.isSettled(503))
        assertFalse(FcmPolicy.isSettled(429))
    }

    @Test fun unsettledRemovalsBackOffAndAreGivenUp() {
        assertTrue(FcmPolicy.sendDue(0, 0L, 1_000L))
        assertFalse(FcmPolicy.sendDue(1, 1_000_000L, 1_030_000L))
        assertTrue(FcmPolicy.sendDue(1, 1_000_000L, 1_061_000L))
        assertEquals(240_000L, FcmPolicy.retryDelayMs(3))
        assertEquals(12L * 3600 * 1000, FcmPolicy.retryDelayMs(60))
        assertFalse("out of attempts", FcmPolicy.sendDue(FcmPolicy.MAX_ATTEMPTS, 0L, Long.MAX_VALUE / 2))
    }

    @Test fun turningNotificationsOffAndOnAgainRegistersAtOnce() {
        assertTrue(FcmPolicy.reRegistrationDue(hasToken = false, hadPendingRemoval = true, lastRegisteredAtMs = 5_000L, nowMs = 6_000L))
        assertTrue(FcmPolicy.reRegistrationDue(false, false, 5_000L, 6_000L))
        assertFalse(FcmPolicy.reRegistrationDue(true, false, 5_000L, 6_000L))
        assertEquals(emptySet<String>(), FcmPolicy.cancelRemoval(FcmPolicy.queueRemoval(emptySet(), "t"), "t"))
    }

    @Test fun aPhoneThatWasOffBeforeTheUpdateCleansUpOnce() {
        assertTrue(FcmPolicy.legacyCleanupNeeded(everSet = true, optedIn = false, hasRegistration = false, done = false))
        assertFalse(FcmPolicy.legacyCleanupNeeded(false, false, false, false))   // never touched the switch: nothing was ever registered
        assertFalse(FcmPolicy.legacyCleanupNeeded(true, false, false, true))
        assertFalse(FcmPolicy.legacyCleanupNeeded(true, true, false, false))
        assertFalse(FcmPolicy.legacyCleanupNeeded(true, false, true, false))
    }

    @Test fun theLegacyTokenIsRemovedOnlyIfNothingChangedWhileGoogleAnswered() {
        assertTrue(FcmPolicy.legacyTokenRemovable(optedInNow = false, hasRegistrationNow = false))
        assertFalse("switched on while the token was on its way", FcmPolicy.legacyTokenRemovable(optedInNow = true, hasRegistrationNow = false))
        assertFalse("registered a token of its own meanwhile", FcmPolicy.legacyTokenRemovable(optedInNow = false, hasRegistrationNow = true))
        assertFalse(FcmPolicy.legacyTokenRemovable(optedInNow = true, hasRegistrationNow = true))
    }
}

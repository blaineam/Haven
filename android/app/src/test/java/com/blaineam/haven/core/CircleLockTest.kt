package com.blaineam.haven.core

import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CircleLockTest {
    @Test fun relocksOnlyAfterTheGrace() {
        val g = CircleLock.RELOCK_GRACE_MS
        assertFalse("still in front", CircleLock.shouldRelock(null, 1_000_000))
        assertFalse("a quick round trip", CircleLock.shouldRelock(1_000, 1_000 + g - 1))
        assertTrue(CircleLock.shouldRelock(1_000, 1_000 + g))
        assertTrue(CircleLock.shouldRelock(1_000, 1_000 + 10 * g))
    }

    @Test fun backgroundingPastTheGraceForgetsEveryUnlock() {
        CircleLock.markUnlocked("c1")
        CircleLock.onBackground(nowMs = 5_000)
        CircleLock.onBackground(nowMs = 6_000)   // a second stop does not restart the clock
        CircleLock.onForeground(nowMs = 5_000 + CircleLock.RELOCK_GRACE_MS)
        // Uninitialised here, so every circle reads as locked AND, after the relock, as needing unlock.
        assertTrue(CircleLock.needsUnlock("c1"))
    }

    @Test fun aQuickReturnKeepsTheUnlock() {
        CircleLock.relockAll()
        CircleLock.markUnlocked("c2")
        CircleLock.onBackground(nowMs = 50_000)
        CircleLock.onForeground(nowMs = 50_500)
        assertFalse(CircleLock.needsUnlock("c2"))
        CircleLock.relockAll()
    }

    @Test fun beforeInitEveryCircleIsLocked() {
        assertTrue("fails closed", CircleLock.isLocked("anything"))
    }

    @Test fun strongBiometricsOrTheDeviceCredential() {
        assertEquals(BIOMETRIC_STRONG or DEVICE_CREDENTIAL, CircleLock.authenticators(30))
        assertEquals(BIOMETRIC_STRONG or DEVICE_CREDENTIAL, CircleLock.authenticators(36))
        assertEquals("Android 10 cannot pair STRONG with the credential", BIOMETRIC_WEAK or DEVICE_CREDENTIAL, CircleLock.authenticators(29))
    }
}

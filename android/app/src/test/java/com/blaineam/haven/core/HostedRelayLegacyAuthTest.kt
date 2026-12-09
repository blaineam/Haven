package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Test

class HostedRelayLegacyAuthTest {
    @Test fun anInstallThatAlreadyHadAnAccountPredatesTheRecordAndANewOneDoesNot() {
        assertEquals(0L, HostedRelayLegacyAuth.installedMs(null, hasAccount = true, nowMs = 1_900_000_000_000L))
        assertEquals(1_900_000_000_000L, HostedRelayLegacyAuth.installedMs(null, hasAccount = false, nowMs = 1_900_000_000_000L))
        assertEquals(5L, HostedRelayLegacyAuth.installedMs(5L, hasAccount = false, nowMs = 9L))
        assertEquals(0L, HostedRelayLegacyAuth.installedMs(0L, hasAccount = false, nowMs = 9L))
    }
}

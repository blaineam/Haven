package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HostedRelayLegacyAuthTest {
    @Test fun anInstallThatAlreadyHeldStatePredatesTheRecordAndANewOneDoesNot() {
        assertEquals(0L, HostedRelayLegacyAuth.installedMs(null, hadPriorState = true, nowMs = 1_900_000_000_000L))
        assertEquals(1_900_000_000_000L, HostedRelayLegacyAuth.installedMs(null, hadPriorState = false, nowMs = 1_900_000_000_000L))
        assertEquals(5L, HostedRelayLegacyAuth.installedMs(5L, hadPriorState = false, nowMs = 9L))
        assertEquals(0L, HostedRelayLegacyAuth.installedMs(0L, hadPriorState = false, nowMs = 9L))
    }

    /** The record is made at the first run, before Haven writes anything: a library's own files do not count as Haven state. */
    @Test fun onlyHavensOwnPreferencesCountAsPriorState() {
        assertFalse("a fresh install", InstallRecord.hadPriorState(emptyList()))
        assertFalse("another library's file", InstallRecord.hadPriorState(listOf("androidx.work.xml", "com.google.android.gms.xml", "WebViewChromiumPrefs.xml")))
        assertFalse("the record's own file", InstallRecord.hadPriorState(listOf("haven.install.xml")))
        assertTrue("an install that had an identity", InstallRecord.hadPriorState(listOf("haven.identity.xml", "haven.install.xml")))
        assertTrue(InstallRecord.hadPriorState(listOf("haven.contacts.xml")))
    }

    /** The dated default end to end: a new install (stamped at first run) after the cut-off is off, an upgrade is on. */
    @Test fun theStampDecidesTheDefaultAcrossTheCutOff() {
        val cutOff = 1_803_859_200_000L   // 2027-03-01 00:00 UTC
        val newInstall = HostedRelayLegacyAuth.installedMs(null, hadPriorState = false, nowMs = cutOff + 1)
        val upgrade = HostedRelayLegacyAuth.installedMs(null, hadPriorState = true, nowMs = cutOff + 1)
        assertTrue("a new install is on or after the cut-off", newInstall >= cutOff)
        assertEquals("an upgrade is 0, so the older signature stays on", 0L, upgrade)
    }
}

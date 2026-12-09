package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class TermsPolicyTest {
    private class MapKv(var version: Int = 0, var at: Long = 0L, val failWrites: Boolean = false) : TermsKv {
        override fun getInt(key: String, default: Int) = if (key == TermsGateState.KEY_VERSION) version else default
        override fun getLong(key: String, default: Long) = if (key == TermsGateState.KEY_AT) at else default
        override fun putAcceptance(version: Int, atMillis: Long) {
            if (failWrites) error("disk full")
            this.version = version; this.at = atMillis
        }
    }

    @Test fun versionTwoIsCurrentAndMatchesTheOtherPlatforms() {
        assertEquals(2, TermsPolicy.CURRENT_VERSION)
        // Apple and desktop carry the same number; keep them in lockstep.
        val root = generateSequence(File("").absoluteFile) { it.parentFile }.firstOrNull { File(it, "apple/HavenApp/TermsPolicy.swift").exists() }
        if (root != null) {
            val swift = File(root, "apple/HavenApp/TermsPolicy.swift").readText()
            assertTrue(swift.contains("currentVersion = ${TermsPolicy.CURRENT_VERSION}"))
            val js = File(root, "desktop/ui/app.js").readText()
            assertTrue(js.contains("const TERMS_VERSION = ${TermsPolicy.CURRENT_VERSION};"))
        }
    }

    @Test fun neverAgreedOrAgreedToAnOlderVersionIsNotAccepted() {
        assertFalse(TermsPolicy.isAccepted(0))
        assertFalse(TermsPolicy.isAccepted(1))
        assertTrue(TermsPolicy.isAccepted(2))
        assertTrue(TermsPolicy.isAccepted(3))
    }

    @Test fun aFreshInstallShowsTheGateAndAgreeingPassesItAndIsRecorded() {
        val kv = MapKv()
        val gate = TermsGateState(kv, clock = { 1234L })
        assertFalse("first launch is gated", gate.accepted)
        gate.accept()
        assertTrue(gate.accepted)
        assertEquals(TermsPolicy.CURRENT_VERSION, kv.version)
        assertEquals("the acceptance is timestamped locally", 1234L, gate.acceptedAt())
    }

    @Test fun aRelaunchAfterAgreeingIsNotGatedAgain() {
        val kv = MapKv(version = TermsPolicy.CURRENT_VERSION, at = 5L)
        assertTrue(TermsGateState(kv).accepted)
    }

    @Test fun aVersionBumpShowsTheGateOnceMore() {
        val kv = MapKv(version = 1)
        val gate = TermsGateState(kv, current = 2)
        assertFalse("a version 1 holder is asked again", gate.accepted)
        gate.accept()
        assertEquals(2, kv.version)
        assertTrue(TermsGateState(kv, current = 2).accepted)
        assertFalse("a later bump asks again", TermsGateState(kv, current = 3).accepted)
    }

    @Test fun anUnwritableStoreNeverTrapsTheUserInTheGate() {
        val gate = TermsGateState(MapKv(failWrites = true))
        gate.accept()
        assertTrue("the session is let through even if the record could not be written", gate.accepted)
    }
}

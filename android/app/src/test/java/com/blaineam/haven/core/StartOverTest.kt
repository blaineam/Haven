package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StartOverTest {
    private val calls = ArrayList<String>()
    private fun dir() = java.nio.file.Files.createTempDirectory("so").toFile()

    @Test fun a_successful_identity_wipe_runs_the_rest_then_restarts_and_leaves_the_marker_for_the_fresh_process() {
        val d = dir()
        val ok = IdentityErase.run(d, { calls += "identity" }, { calls += "rest" }, { calls += "restart" })
        assertTrue(ok)
        assertEquals(listOf("identity", "rest", "restart"), calls)
        assertTrue("the heavy wipe and the marker's deletion belong to the next process", IdentityErase.pending(d))
    }

    @Test fun a_failed_identity_wipe_touches_nothing_else_and_does_not_restart() {
        val d = dir()
        val ok = IdentityErase.run(d, { throw IllegalStateException("could not persist identity reset") }, { calls += "rest" }, { calls += "restart" })
        assertFalse(ok)
        assertEquals(emptyList<String>(), calls)
        assertFalse(IdentityErase.pending(d))
    }

    @Test fun even_a_security_failure_is_reported_not_swallowed_into_a_restart() {
        val ok = IdentityErase.run(dir(), { throw SecurityException("keystore") }, { calls += "rest" }, { calls += "restart" })
        assertFalse(ok); assertTrue(calls.isEmpty())
    }

    @Test fun best_effort_failures_in_the_light_resets_do_not_block_the_restart() {
        val ok = IdentityErase.run(dir(), { calls += "identity" }, { error("avatar store") }, { calls += "restart" })
        assertTrue(ok)
        assertEquals(listOf("identity", "restart"), calls)
    }
}

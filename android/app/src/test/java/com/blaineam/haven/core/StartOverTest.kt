package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StartOverTest {
    private val calls = ArrayList<String>()

    @Test fun a_successful_identity_wipe_runs_the_rest_then_restarts_in_that_order() {
        val ok = startOverWith({ calls += "identity" }, { calls += "rest" }, { calls += "restart" })
        assertTrue(ok)
        assertEquals(listOf("identity", "rest", "restart"), calls)
    }

    @Test fun a_failed_identity_wipe_touches_nothing_else_and_does_not_restart() {
        val ok = startOverWith({ throw IllegalStateException("could not persist identity reset") }, { calls += "rest" }, { calls += "restart" })
        assertFalse(ok)
        assertEquals(emptyList<String>(), calls)
    }

    @Test fun even_an_error_class_failure_is_reported_not_swallowed_into_a_restart() {
        val ok = startOverWith({ throw SecurityException("keystore") }, { calls += "rest" }, { calls += "restart" })
        assertFalse(ok); assertTrue(calls.isEmpty())
    }

    @Test fun best_effort_wipes_are_the_callers_responsibility_and_do_not_block_the_restart() {
        // wipeRest is expected to swallow its own failures (each step is runCatching); a normal return still restarts.
        val ok = startOverWith({ calls += "identity" }, { runCatching { error("avatar store") }; calls += "rest" }, { calls += "restart" })
        assertTrue(ok)
        assertEquals(listOf("identity", "rest", "restart"), calls)
    }
}

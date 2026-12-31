package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** One failed request is not a relay that is gone. */
class RelayDoorTest {
    @Test fun a_relay_that_keeps_failing_is_left_alone_longer_each_time() {
        val r = RelayDoor.Record()
        var now = 1_000_000L
        val waits = List(6) { val until = r.failed(now)!!; val w = until - now; now = until; w }
        assertEquals(listOf(5_000L, 15_000L, 45_000L, 120_000L, 120_000L, 120_000L), waits)
    }

    @Test fun an_answer_starts_over() {
        val r = RelayDoor.Record()
        repeat(3) { r.failed(1_000L) }
        r.answered(2_000L)
        assertEquals(100_000L + 5_000L, r.failed(100_000L))
    }

    @Test fun one_file_that_hangs_does_not_close_a_relay_that_is_answering() {
        val r = RelayDoor.Record()
        r.answered(50_000L)
        repeat(RelayDoor.FAILURES_DESPITE_ANSWERS - 1) { assertNull(r.failed(51_000L)) }
        assertEquals("but it does close when nothing gets through any more", 56_000L, r.failed(51_000L))
    }

    @Test fun a_relay_that_answered_moments_ago_goes_first_until_it_fails() {
        val r = RelayDoor.Record()
        assertFalse("nothing known yet", r.proven(1_000L))
        r.answered(1_000L)
        assertTrue(r.proven(2_000L))
        assertFalse("long ago", r.proven(1_000L + RelayDoor.PROVEN_MS))
        r.failed(2_000L)
        assertFalse(r.proven(2_001L))
    }

    @Test fun only_an_unverified_or_busy_answer_is_worth_asking_again_at_once() {
        assertEquals(0L, RelayDoor.retryAfterMs(HavenNet.RelayForbidden(401)))
        assertNull(RelayDoor.retryAfterMs(HavenNet.RelayForbidden(403)))
        assertEquals(3_000L, RelayDoor.retryAfterMs(RelayBusy(503, RelayDoor.busyWaitMs("3"))))
        assertNull(RelayDoor.retryAfterMs(java.io.IOException("http 500")))
        assertNull(RelayDoor.retryAfterMs(null))
        assertEquals("a long wait is not slept through", RelayDoor.BUSY_WAIT_MAX_MS, RelayDoor.busyWaitMs("600"))
        assertEquals(RelayDoor.BUSY_WAIT_MS, RelayDoor.busyWaitMs("Wed, 21 Oct 2026 07:28:00 GMT"))
    }
}

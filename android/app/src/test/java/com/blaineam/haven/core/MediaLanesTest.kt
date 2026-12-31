package com.blaineam.haven.core

import com.blaineam.haven.core.MediaLanes.Lane.BACKLOG
import com.blaineam.haven.core.MediaLanes.Lane.PRIORITY
import com.blaineam.haven.core.MediaLanes.Lane.VIEW
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Who goes next: what is on screen, then what just arrived, then the rest. */
class MediaLanesTest {
    private val lanes = MediaLanes<String>()
    private fun put(key: String, lane: MediaLanes.Lane) = lanes.offer(key, lane, key)
    private fun drain(lowest: MediaLanes.Lane = BACKLOG) =
        generateSequence { lanes.poll(lowest)?.job }.toList()

    @Test fun what_is_on_screen_goes_first_and_the_last_one_seen_leads() {
        put("old1", BACKLOG); put("new1", PRIORITY); put("seen1", VIEW); put("old2", BACKLOG); put("seen2", VIEW); put("new2", PRIORITY)
        assertEquals(listOf("seen2", "seen1", "new1", "new2", "old1", "old2"), drain())
    }

    @Test fun asking_again_moves_up_and_never_down() {
        put("a", BACKLOG); put("b", BACKLOG); put("c", BACKLOG)
        assertTrue("it came on screen while it waited", put("c", VIEW))
        assertFalse(put("c", BACKLOG)); assertFalse(put("c", PRIORITY))
        assertFalse("asked for twice at the same place", put("a", BACKLOG))
        assertEquals(listOf("c", "a", "b"), drain())
    }

    @Test fun a_key_being_worked_on_is_not_lined_up_again_until_it_is_done() {
        put("a", BACKLOG)
        val t = lanes.poll(BACKLOG)!!
        assertFalse(put("a", VIEW))
        assertNull(lanes.poll(BACKLOG))
        lanes.done(t.key)
        assertTrue(put("a", VIEW))
    }

    @Test fun some_hands_are_kept_free_of_the_backlog() {
        put("old", BACKLOG)
        assertNull(lanes.poll(PRIORITY))
        put("new", PRIORITY)
        assertEquals("new", lanes.poll(PRIORITY)!!.job)
    }

    @Test fun a_backlog_download_gives_way_while_something_ahead_waits_or_runs() {
        put("old", BACKLOG); lanes.poll(BACKLOG)
        assertFalse(lanes.somethingAheadOf("old"))
        put("new", PRIORITY); assertTrue(lanes.somethingAheadOf("old"))
        lanes.poll(PRIORITY); assertTrue("still running", lanes.somethingAheadOf("old"))
        assertFalse("the one in front gives way to nobody", lanes.somethingAheadOf("new"))
        lanes.done("new"); assertFalse(lanes.somethingAheadOf("old"))
        put("new2", PRIORITY); put("old", VIEW)   // now it is itself on screen
        assertFalse(lanes.somethingAheadOf("old"))
    }

    @Test fun a_waiting_hand_wakes_when_work_it_may_take_arrives() = runBlocking {
        withTimeout(5_000) {
            val ahead = async { lanes.take(PRIORITY).job }
            yield(); put("old", BACKLOG); yield()
            assertFalse(ahead.isCompleted)
            put("new", PRIORITY)
            assertEquals("new", ahead.await())
        }
    }

    @Test fun the_backlog_is_bounded_and_forgets_the_oldest() {
        val small = MediaLanes<String>(cap = 2)
        for (k in listOf("a", "b", "c")) small.offer(k, BACKLOG, k)
        assertEquals("b", small.poll(BACKLOG)!!.job)
    }
}

package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The calm-animation state machine: finite play, rest, re-arm, one large at a time, modes. */
class AnimationPolicyTest {
    private fun sched(mode: MotionSetting = MotionSetting.AUTO) = PlaybackScheduler().also { it.mode = mode }

    @Test fun run_length_is_two_loops_floored_at_3s_capped_at_6s() {
        assertEquals(3000L, PlaybackScheduler.runMillis(0))
        assertEquals(3000L, PlaybackScheduler.runMillis(1000))      // 2 loops = 2 s → floor 3 s
        assertEquals(4000L, PlaybackScheduler.runMillis(2000))
        assertEquals(6000L, PlaybackScheduler.runMillis(5000))      // 10 s → cap
    }

    @Test fun system_calm_down_signals_turn_auto_into_tap_but_never_stays_never() {
        val e = PlaybackScheduler.Companion::effective
        assertEquals(MotionSetting.AUTO, e(MotionSetting.AUTO, false, false, false))
        assertEquals(MotionSetting.TAP, e(MotionSetting.AUTO, true, false, false))
        assertEquals(MotionSetting.TAP, e(MotionSetting.AUTO, false, true, false))
        assertEquals(MotionSetting.TAP, e(MotionSetting.AUTO, false, false, true))
        assertEquals(MotionSetting.NEVER, e(MotionSetting.NEVER, true, true, true))
        assertEquals(MotionSetting.TAP, e(MotionSetting.TAP, false, false, false))
    }

    @Test fun plays_when_visible_then_rests_after_the_finite_run() {
        val s = sched()
        s.report("g", 0.9f, true, 1000, now = 0)
        assertEquals(setOf("g"), s.playing(0))
        assertEquals(3000L, s.nextDeadline()!! - 0)
        assertEquals(setOf("g"), s.playing(2999))
        assertEquals(emptySet<String>(), s.playing(3000))
        assertEquals(emptySet<String>(), s.playing(60_000))          // does NOT restart by itself
    }

    @Test fun mostly_hidden_does_not_start() {
        val s = sched()
        s.report("g", 0.4f, true, 1000, now = 0)
        assertEquals(emptySet<String>(), s.playing(0))
    }

    @Test fun replays_after_an_absence_of_a_second_but_not_a_flick() {
        val s = sched()
        s.report("g", 1f, true, 1000, 0); s.playing(0)
        s.playing(3000)                                              // rested
        s.report("g", 0f, true, 1000, 4000)                          // scrolled away
        s.report("g", 1f, true, 1000, 4500)                          // back after 0.5 s: no re-arm
        assertEquals(emptySet<String>(), s.playing(4500))
        s.report("g", 0f, true, 1000, 5000)
        s.report("g", 1f, true, 1000, 6000)                          // back after 1 s: plays again
        assertEquals(setOf("g"), s.playing(6000))
    }

    @Test fun leaving_mid_play_stops_it() {
        val s = sched()
        s.report("g", 1f, true, 1000, 0); s.playing(0)
        s.report("g", 0f, true, 1000, 1000)
        assertEquals(emptySet<String>(), s.playing(1000))
    }

    @Test fun only_one_large_plays_at_a_time_the_most_visible_first() {
        val s = sched()
        s.report("a", 0.6f, true, 1000, 0)
        s.report("b", 0.95f, true, 1000, 0)
        assertEquals(setOf("b"), s.playing(0))
        assertEquals(setOf("b"), s.playing(1000))                    // a keeps waiting
        assertEquals(setOf("a"), s.playing(3000))                    // b rested → a gets its turn
    }

    @Test fun emoji_sized_ones_play_together_alongside_a_large_one() {
        val s = sched()
        s.report("big", 1f, true, 1000, 0)
        s.report("e1", 1f, false, 300, 0)
        s.report("e2", 0.7f, false, 300, 0)
        assertEquals(setOf("big", "e1", "e2"), s.playing(0))
    }

    @Test fun tap_mode_waits_for_a_tap_and_a_tap_replays() {
        val s = sched(MotionSetting.TAP)
        s.report("g", 1f, true, 1000, 0)
        assertEquals(emptySet<String>(), s.playing(0))
        s.tap("g", 100)
        assertEquals(setOf("g"), s.playing(100))
        assertEquals(emptySet<String>(), s.playing(3100))
        s.tap("g", 5000)
        assertEquals(setOf("g"), s.playing(5000))
    }

    @Test fun a_tap_on_one_large_image_takes_over_from_another() {
        val s = sched()
        s.report("a", 1f, true, 1000, 0); s.report("b", 0.6f, true, 1000, 0)
        s.playing(0)
        s.tap("b", 500)
        assertEquals(setOf("b"), s.playing(500))
    }

    @Test fun never_mode_never_plays_not_even_on_tap() {
        val s = sched(MotionSetting.NEVER)
        s.report("g", 1f, true, 1000, 0)
        s.tap("g", 0)
        assertTrue(s.playing(0).isEmpty())
        assertFalse(s.playing(10_000).contains("g"))
    }
}

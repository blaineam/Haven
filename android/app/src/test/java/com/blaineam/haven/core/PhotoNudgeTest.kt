package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The profile photo suggestion: only with a friend and no photo, a month apart, three times at most. */
class PhotoNudgeTest {
    private val now = 1_800_000_000_000L
    private val rest = PhotoNudgeState.REST_MS

    @Test fun it_waits_for_a_friend_and_stops_with_a_photo() {
        assertFalse(PhotoNudgeState().isDue(hasPhoto = false, friends = 0, now = now))
        assertTrue(PhotoNudgeState().isDue(hasPhoto = false, friends = 1, now = now))
        assertFalse(PhotoNudgeState().isDue(hasPhoto = true, friends = 9, now = now))
    }

    @Test fun dismissing_hides_it_for_a_month_and_the_third_time_for_good() {
        var nudge = PhotoNudgeState()
        var t = now
        for (left in listOf(true, true, false)) {
            nudge = nudge.dismissed(t)
            assertFalse(nudge.isDue(false, 1, t + rest - 1))
            t += rest
            assertEquals(left, nudge.isDue(false, 1, t))
        }
        assertFalse(nudge.isDue(false, 1, t + rest * 100))
    }
}

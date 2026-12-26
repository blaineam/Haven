package com.blaineam.haven.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The one size a Klipy card and its loaded GIF share. */
class KlipyBoxTest {
    private fun box(aspect: Float, available: Int) = klipyBoxSize(aspect, available, max = 320, minWidth = 150, minHeight = 72)

    @Test fun an_ordinary_gif_keeps_its_shape() {
        assertEquals(Pair(320, 180), box(16f / 9f, 1000))
        assertEquals(Pair(200, 200), box(1f, 200))
    }

    @Test fun tall_and_wide_ones_stay_inside_the_limits_with_room_for_the_words() {
        for (aspect in listOf(0.01f, 0.4f, 1f, 2.5f, 40f, 0f, -1f, Float.NaN, Float.POSITIVE_INFINITY)) for (available in listOf(0, 100, 240, 5000)) {
            val (w, h) = box(aspect, available)
            assertTrue("$aspect in $available: $w", w in 1..320 && w <= maxOf(available, 1))
            assertTrue("$aspect in $available: $h", h in 72..320)
            if (available >= 150) assertTrue("$aspect in $available: $w", w >= 150)
        }
    }
}

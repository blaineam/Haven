package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The profile photo's crop: what it covers, that it never leaves the picture, and that a pinch holds its point. */
class AvatarCropTest {
    private val w = 4000
    private val h = 3000

    private fun assertInside(c: AvatarCrop, width: Int, height: Int) {
        val s = c.square(width, height)
        assertTrue("$s", s.left >= -0.01f && s.top >= -0.01f && s.left + s.side <= width + 0.01f && s.top + s.side <= height + 0.01f)
    }

    @Test fun it_starts_as_the_middle_square_haven_always_showed() {
        assertEquals(AvatarCrop.Square(500f, 0f, 3000f), AvatarCrop().square(w, h))
        assertEquals(AvatarCrop.Square(0f, 420f, 1080f), AvatarCrop().square(1080, 1920))
        assertEquals(AvatarCrop(), AvatarCrop().clamped(w, h))
    }

    @Test fun dragging_follows_the_finger_and_stops_at_the_edge() {
        val c = AvatarCrop().dragged(0.1f, 0f, w, h)
        assertEquals(200f, c.square(w, h).left, 0.01f)
        assertEquals(0f, c.dragged(9f, 9f, w, h).square(w, h).left, 0.01f)
        assertEquals(1000f, c.dragged(-9f, -9f, w, h).square(w, h).left, 0.01f)
    }

    @Test fun zooming_keeps_the_point_under_the_fingers() {
        val start = AvatarCrop(0.4f, 0.5f, 2f)
        val before = start.square(w, h)
        val after = start.zoomedTo(4f, w, h, 0.25f, 0.75f).square(w, h)
        assertEquals(before.left + 0.25f * before.side, after.left + 0.25f * after.side, 0.01f)
        assertEquals(before.top + 0.75f * before.side, after.top + 0.75f * after.side, 0.01f)
        val out = start.zoomedTo(4f, w, h, 0f, 0f).zoomedTo(0.1f, w, h)
        assertEquals(1f, out.zoom, 0f)
        assertInside(out, w, h)
    }

    @Test fun zoom_stops_where_the_photo_friends_see_would_blur() {
        assertEquals(8f, AvatarCrop.maxZoom(w, h), 0f)
        assertEquals(192f, AvatarCrop().zoomedTo(100f, 1080, 1920).square(1080, 1920).side, 0.01f)
        assertEquals("a small picture still zooms", 3f, AvatarCrop.maxZoom(200, 100), 0f)
    }

    @Test fun the_slider_covers_the_whole_range() {
        assertEquals(0f, AvatarCrop().sliderValue(w, h), 0f)
        assertEquals(8f, AvatarCrop.zoomAt(1f, w, h), 0.001f)
        assertEquals(0.5f, AvatarCrop().zoomedTo(AvatarCrop.zoomAt(0.5f, w, h), w, h).sliderValue(w, h), 0.001f)
    }

    @Test fun steps_never_leave_the_picture() {
        var c = AvatarCrop().zoomedTo(2f, w, h)
        repeat(100) { c = c.dragged(AvatarCrop.NUDGE, -AvatarCrop.NUDGE, w, h) }
        assertInside(c, w, h)
        assertInside(AvatarCrop(Float.NaN, 9f, Float.POSITIVE_INFINITY).clamped(w, h), w, h)
    }
}

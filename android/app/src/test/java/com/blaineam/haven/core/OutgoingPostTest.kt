package com.blaineam.haven.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.haven_ffi.TrackRefFfi

/** Posting ends for the person at the tap on Post: what goes on without them, and when it stops. Apple PostingPlanTests parity. */
class OutgoingPostTest {
    private val a = PendingAttachment.token()
    private val b = PendingAttachment.token()
    private fun post(vararg media: String) = OutgoingPost("1", "hi", media.toList(), listOf(OutgoingPost.Target("c", 5)))

    @Test fun items_land_in_the_order_picked_whatever_order_they_get_ready_in() {
        var p = post(a, "img_x", b)
        assertFalse(p.ready)
        p = p.landed(b, listOf("img_still", "vid_2")).landed(a, listOf("vid_1"))
        assertEquals(listOf("vid_1", "img_x", "img_still", "vid_2"), p.media)
        assertTrue(p.ready)
    }

    @Test fun something_that_could_not_be_added_is_asked_about_not_left_out_silently() {
        val p = post(a, "img_x").landed(a, emptyList())
        assertEquals(OutgoingPost.Hold.MISSING, p.hold)
        assertFalse(p.ready)
        assertEquals(p, p.landed(b, emptyList()))
    }

    @Test fun it_survives_a_restart_with_the_time_that_makes_its_id() {
        val p = post(a, "img_x").copy(music = TrackRefFfi("i", "t", "a", "u", 9uL), retentionSecs = 60, highQuality = true,
            fullSize = true, hold = OutgoingPost.Hold.FULL_SIZE).done("c", "e1")
        assertEquals(p, OutgoingPost.fromJson(JSONObject(p.toJson().toString())))
        assertNull(OutgoingPost.fromJson(JSONObject("{}")))
        val plain = post("img_x")
        assertEquals(plain, OutgoingPost.fromJson(JSONObject(plain.toJson().toString())))
    }

    @Test fun when_it_stops() {
        fun end(preparing: Int = 0, held: Int = 0, files: Int = 0, events: Int = 0, silent: Long = 0, answering: Boolean = false, open: Boolean = false) =
            PostingEnd.now(preparing, held, files, events, silent, answering, open)
        assertEquals(PostingEnd.State.DONE, end())
        assertEquals(PostingEnd.State.NEEDS_AUTHOR, end(held = 1))
        assertEquals("compressing needs no relay", PostingEnd.State.GO_ON, end(preparing = 1, silent = 600_000))
        assertEquals("a dropped connection comes back", PostingEnd.State.GO_ON, end(files = 1, silent = 30_000))
        assertEquals(PostingEnd.State.NOBODY_THERE, end(files = 1, silent = 90_000))
        assertEquals("one large part over a slow line", PostingEnd.State.GO_ON, end(files = 1, silent = 300_000, answering = true))
        assertEquals(PostingEnd.State.GO_ON, end(events = 1, silent = 600_000, open = true))
    }

    @Test fun the_bar_is_half_compressing_half_sending() {
        assertEquals(0.25f, PostingEnd.fraction(0.5f, true, 0, 0), 0.001f)
        assertEquals(0.75f, PostingEnd.fraction(null, true, 2, 4), 0.001f)
        assertEquals(0.5f, PostingEnd.fraction(null, false, 2, 4), 0.001f)
    }

    @Test fun pieces_cover_the_video_without_gap_or_overlap() {
        for (s in listOf(0.4, 9.9, 10.0, 12.9, 13.0, 60.0, 61.5, 899.97)) {
            val c = VideoPieces.cut(s)
            assertEquals(0.0, c.first().first, 0.0)
            assertEquals(s, c.last().second, 1e-9)
            for ((x, y) in c.zipWithNext()) assertEquals(x.second, y.first, 1e-9)
            assertTrue(c.all { it.second > it.first && it.second - it.first < 13.001 })
        }
        assertTrue(VideoPieces.cut(0.0).isEmpty() && VideoPieces.cut(Double.NaN).isEmpty())
    }

    @Test fun it_goes_on_with_the_first_piece_that_is_missing_and_only_of_the_same_file() {
        val p = VideoPieces(9, 40.0, 1, 2_400_000, setOf(0, 1, 3))
        assertEquals(2, p.next)
        assertNull(p.copy(finished = setOf(0, 1, 2, 3)).next)
        assertEquals(p, VideoPieces.fromJson(p.toJson()))
        assertTrue(p.fits(9, 40.0))
        val finer = p.copy(high = true)
        assertEquals(finer, VideoPieces.fromJson(finer.toJson()))
        assertFalse("pieces of the other look", p.fits(9, 40.0, high = true)); assertTrue(finer.fits(9, 40.0, high = true))
        assertFalse(p.fits(10, 40.0)); assertFalse(p.fits(9, 41.0)); assertFalse(p.copy(finished = setOf(7)).fits(9, 40.0))
    }
}

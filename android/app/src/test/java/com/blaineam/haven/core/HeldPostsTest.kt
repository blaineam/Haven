package com.blaineam.haven.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The hold/release decision, the held-post store, and the two progress calculations. */
class HeldPostsTest {
    private val video = "vid_" + "a1".repeat(32)
    private val video2 = "vid_" + "b2".repeat(32)
    private val photo = "img_" + "c3".repeat(32)
    private val me = "0e".repeat(32)
    private val nas = "ab".repeat(32)

    // ---- the decision ---------------------------------------------------------------------------

    @Test fun only_the_videos_a_post_shows_are_waited_for() {
        val poster = "img_" + "d4".repeat(32)
        val original = "vid_" + "e5".repeat(32)
        val media = MediaVariants.composeVideoMedia(poster, video, original) + photo
        assertEquals(listOf(video), HeldPostPolicy.videos(media))
        assertTrue(HeldPostPolicy.videos(listOf(photo, "geo:1,2")).isEmpty())
    }

    @Test fun a_circle_with_no_relay_has_nothing_to_wait_for() {
        assertTrue(HeldPostPolicy.watchable(listOf(video), circleHasRelay = false) { false })
        assertFalse(HeldPostPolicy.watchable(listOf(video), circleHasRelay = true) { false })
    }

    @Test fun every_video_must_be_readable_not_just_one() {
        assertFalse(HeldPostPolicy.watchable(listOf(video, video2), true) { it == video })
        assertTrue(HeldPostPolicy.watchable(listOf(video, video2), true) { true })
    }

    @Test fun landing_on_my_own_relay_alone_does_not_count_while_the_circle_has_another() {
        assertFalse(HeldPostPolicy.friendReadable(listOf(me, nas), setOf(me), setOf(me)))
        assertTrue(HeldPostPolicy.friendReadable(listOf(me, nas), setOf(me), setOf(me, nas)))
    }

    @Test fun my_own_relay_counts_when_it_is_the_only_one_the_circle_uses() {
        assertTrue(HeldPostPolicy.friendReadable(listOf(me), setOf(me), setOf(me)))
        assertFalse(HeldPostPolicy.friendReadable(listOf(me), setOf(me), emptySet()))
        assertFalse("another circle's relay is not the one this circle reads",
            HeldPostPolicy.friendReadable(listOf(me), setOf(me), setOf(nas)))
    }

    @Test fun a_relay_the_circle_does_not_use_does_not_count_and_a_bucket_only_circle_takes_any_but_mine() {
        assertFalse(HeldPostPolicy.friendReadable(listOf(nas), setOf(me), setOf("cd".repeat(32))))
        assertTrue(HeldPostPolicy.friendReadable(emptyList(), setOf(me), setOf(nas)))
        assertFalse(HeldPostPolicy.friendReadable(emptyList(), setOf(me), setOf(me)))
    }

    // ---- upload progress ------------------------------------------------------------------------

    @Test fun nothing_measurable_is_indeterminate() {
        assertNull(HeldPostPolicy.uploadFraction(listOf(video), { false }, { null }))
        assertNull(HeldPostPolicy.uploadFraction(emptyList(), { true }, { 1.0 }))
    }

    @Test fun progress_is_aggregated_over_the_posts_videos() {
        assertEquals(0.25, HeldPostPolicy.uploadFraction(listOf(video, video2), { false },
            { if (it == video) 0.5 else null })!!, 1e-9)
        assertEquals(0.75, HeldPostPolicy.uploadFraction(listOf(video, video2), { it == video },
            { if (it == video2) 0.5 else null })!!, 1e-9)
        assertEquals(1.0, HeldPostPolicy.uploadFraction(listOf(video), { false }, { 7.0 })!!, 1e-9)
    }

    // ---- the store ------------------------------------------------------------------------------

    private fun post(id: String) = HeldPost(id, "c1", byteArrayOf(1, 2, -3), listOf(nas), "words \"quoted\"",
        listOf(video, MediaVariants.posterMarker(video, photo), photo), story = true)

    @Test fun a_held_post_survives_a_restart_with_every_field() {
        val ctx = FakeContext()
        HeldPostStore.init(ctx)
        HeldPostStore.add(post("e1"))
        HeldPostStore.init(FakeContext(ctx.allPrefs))
        val back = HeldPostStore.items.single()
        assertEquals(post("e1"), back)
        assertArrayEquals(byteArrayOf(1, 2, -3), back.env)
        assertEquals(listOf("e1"), HeldPostStore.ids())
    }

    @Test fun it_is_taken_out_exactly_once_and_stays_out_after_a_restart() {
        val ctx = FakeContext()
        HeldPostStore.init(ctx)
        HeldPostStore.add(post("e1")); HeldPostStore.add(post("e1")); HeldPostStore.add(post("e2"))
        val takes = java.util.concurrent.ConcurrentLinkedQueue<HeldPost?>()
        (1..8).map { Thread { takes.add(HeldPostStore.take("e1")) } }.onEach { it.start() }.forEach { it.join() }
        assertEquals(1, takes.count { it != null })
        HeldPostStore.init(FakeContext(ctx.allPrefs))
        assertEquals(listOf("e2"), HeldPostStore.ids())
    }

    @Test fun a_wipe_leaves_nothing_for_the_next_identity() {
        val ctx = FakeContext()
        HeldPostStore.init(ctx)
        HeldPostStore.add(post("e1"))
        HeldPostStore.wipe()
        assertTrue(HeldPostStore.items.isEmpty())
        HeldPostStore.init(FakeContext(ctx.allPrefs))
        assertTrue(HeldPostStore.items.isEmpty())
    }

    @Test fun a_damaged_record_is_skipped_not_fatal() {
        val ctx = FakeContext()
        ctx.prefs("haven.heldposts").data["items"] = "[{\"id\":\"x\"}]"
        HeldPostStore.init(ctx)
        assertTrue(HeldPostStore.items.isEmpty())
        ctx.prefs("haven.heldposts").data["items"] = "not json"
        HeldPostStore.init(ctx)
        assertTrue(HeldPostStore.items.isEmpty())
    }

    @Test fun windows_are_recorded_only_for_held_media_and_forgotten_with_the_post() {
        HeldPostStore.init(FakeContext())
        HeldPostStore.noteWindows(nas, video, 1, 4)
        assertNull(HeldPostStore.measured(video))
        HeldPostStore.add(post("e1"))
        assertTrue(HeldPostStore.holdsRef(photo))
        HeldPostStore.noteWindows(nas, video, 1, 4)
        HeldPostStore.noteWindows(me, video, 3, 4)
        assertEquals(0.75, HeldPostStore.measured(video)!!, 1e-9)
        HeldPostStore.noteWindows(me, video, 1, 4)   // a fresh seal starts over on that relay
        assertEquals(0.25, HeldPostStore.measured(video)!!, 1e-9)
        assertNotNull(HeldPostStore.take("e1"))
        assertNull(HeldPostStore.measured(video))
    }

    // ---- compression progress -------------------------------------------------------------------

    @Test fun the_meter_reports_each_whole_percent_once_and_never_goes_back() {
        val seen = ArrayList<Int>()
        val m = TranscodeProgressMeter(durationUs = 10_000_000, pass = 2) { assertEquals(2, it.pass); seen += it.percent }
        for (us in listOf(0L, 40_000L, 90_000L, 100_000L, 150_000L, 5_000_000L, 4_000_000L, 10_000_000L, 12_000_000L)) m.sample(us)
        assertEquals(listOf(0, 1, 50, 100), seen)
    }

    @Test fun timestamps_are_measured_from_the_first_one() {
        val seen = ArrayList<Int>()
        val m = TranscodeProgressMeter(2_000_000, 1) { seen += it.percent }
        m.sample(7_000_000); m.sample(8_000_000)
        assertEquals(listOf(0, 50), seen)
    }

    @Test fun an_unknown_length_stays_indeterminate() {
        val m = TranscodeProgressMeter(0, 1) { error("no progress without a duration") }
        m.sample(1); m.sample(2_000_000)
    }

    @Test fun every_whole_percent_survives_the_float_round_trip() {
        for (p in 0..100) assertEquals(p, VideoProgress(p / 100f, 1).percent)
    }
}

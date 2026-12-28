package com.blaineam.haven.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What an alert waits for, and that the wait always ends. */
@OptIn(ExperimentalCoroutinesApi::class)
class AlertHoldTest {
    private val media = listOf("img_a", "thumb:img_a:img_t", "preview:img_a:img_p", "aud_b", "geo:1,2", "vid_c", "poster:vid_c:img_s", "img_s")

    @Test fun one_look_at_each_picture_is_enough() {
        assertEquals(listOf(listOf("img_a", "img_p", "img_t"), listOf("aud_b")), AlertHold.firstLooks(media))
        assertEquals("on the receiving side a video counts by its still",
            listOf("vid_c", "img_s"), AlertHold.firstLooks(media, videoStills = true).last())
        assertTrue("a video without a still would mean waiting for all of it",
            AlertHold.firstLooks(listOf("vid_x"), videoStills = true).isEmpty())
        assertTrue("a reaction, a comment, a text", AlertHold.firstLooks(emptyList()).isEmpty())
        assertEquals(listOf("img_g"), AlertHold.reactionMedia("gif:img_g"))
        assertTrue(AlertHold.reactionMedia("❤️").isEmpty())
        val looks = AlertHold.firstLooks(media)
        assertFalse(AlertHold.ready(looks) { it == "img_t" })
        assertTrue(AlertHold.ready(looks) { it == "img_t" || it == "aud_b" })
    }

    @Test fun the_alert_leaves_when_the_content_has_landed_and_not_before() = runTest {
        val landed = CompletableDeferred<Unit>()
        val there = HashSet<String>()
        var went: Long? = null
        launch { assertTrue(AlertHold.wait(landed, listOf(listOf("img_a", "img_t"))) { it in there }); went = currentTime }
        delay(3_000); assertEquals(null, went)
        landed.complete(Unit)
        delay(2_000); assertEquals("uploaded, but nothing to look at", null, went)
        there += "img_t"
        delay(1_000); assertTrue(went!! in 5_000L..5_300L)
    }

    @Test fun content_that_never_arrives_delays_the_alert_but_never_cancels_it() = runTest {
        assertFalse(AlertHold.wait(CompletableDeferred(), emptyList()) { true })
        assertEquals(AlertHold.HOLD_MS, currentTime)
        assertFalse(AlertHold.wait(null, listOf(listOf("img_a"))) { false })
        assertEquals(2 * AlertHold.HOLD_MS, currentTime)
    }

    @Test fun what_was_taken_back_is_never_the_news() {
        data class Item(val id: String, val at: ULong, val gone: Boolean = false)
        fun newest(items: List<Item>, announced: String? = null) =
            AlertHold.newest(items, { it.at }, { it.gone }) { it.id == announced }?.id
        assertEquals("b", newest(listOf(Item("a", 1uL), Item("b", 2uL))))
        val gone = listOf(Item("a", 1uL), Item("b", 2uL, gone = true))
        assertEquals("b came and went unseen: a is still news", "a", newest(gone))
        assertEquals("b was announced, then taken back: a is not news now", null, newest(gone, announced = "b"))
        assertEquals(null, newest(gone.drop(1)))
        assertEquals(null, newest(emptyList()))
    }
}

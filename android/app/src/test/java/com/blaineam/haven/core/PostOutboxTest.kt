package com.blaineam.haven.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.haven_ffi.CircleInfoFfi
import java.io.File

/** Post is tapped while a video is still being made smaller, and then the person leaves, or Haven is ended. */
class PostOutboxTest {
    private val env = NetEnv()
    private val video = "vid_" + "ab".repeat(32)
    private val gate = CompletableDeferred<Unit>()
    private var started = 0

    @Before fun setUp() {
        env.up(withRelay = false)
        CircleSettings.init(env.ctx)
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u), CircleInfoFfi("two", "Two", 2u))
        env.social.authorOk = "ENV".toByteArray()
        env.social.remembersAuthored = true
        PostOutbox.forgetForTest()
        PostOutbox.init(env.ctx)
        PostOutbox.prepare = { file, _, _, _, _ -> started++; assertTrue(file.isFile); gate.await(); Prepared.Ready(listOf(video)) }
    }
    @After fun tearDown() { PostOutbox.wipe(); PostOutbox.forgetForTest(); env.down() }

    private fun until(cond: () -> Boolean) = runBlocking { withTimeout(15_000) { while (!cond()) yield() } }
    private fun token() = PendingAttachment.token()
    private val root get() = File(env.ctx.filesDir, "haven-posting")
    private fun keep(token: String) = PostingFiles(root).place(token, video = true) { it.write(ByteArray(10)) }
    private fun posts() = env.social.authored.filter { it.verb == "post" }
    /** Ended by Android or the person, and opened again. */
    private fun restart() { PostOutbox.forgetForTest(); PostOutbox.init(env.ctx) }

    @Test fun post_does_not_wait_and_goes_out_by_itself_when_the_video_is_ready() {
        val t = token(); keep(t)
        val p = PostOutbox.send("hello", listOf(t), null, null, false, listOf("default"))
        until { started == 1 }
        assertTrue("friends get it when it is ready, not before", posts().isEmpty())
        assertEquals(listOf(p.id), PostOutbox.posts.value.map { it.id })
        gate.complete(Unit)
        until { PostOutbox.posts.value.isEmpty() }
        assertEquals(1, posts().size)
        assertFalse("the camera file is not kept", File(root, t.removePrefix(PendingAttachment.PREFIX)).exists())
    }

    @Test fun ended_in_the_middle_it_goes_on_from_disk_with_the_same_time() {
        val t = token(); keep(t)
        PostOutbox.send("hello", listOf(t), null, null, false, listOf("default"), nowMs = 1_767_000_000_123)
        until { started == 1 }
        restart()
        assertEquals(listOf("hello"), PostOutbox.posts.value.map { it.body })
        assertEquals(1_767_000_000_123, PostOutbox.posts.value.single().targets.single().createdAt)
        PostOutbox.prepare = { _, _, _, work, _ -> assertNotNull("with the pieces that were finished", work); Prepared.Ready(listOf(video)) }
        PostOutbox.resume()
        until { PostOutbox.posts.value.isEmpty() }
        assertEquals(1, posts().size)
    }

    @Test fun ended_between_writing_it_and_noting_that_down_it_is_still_one_post() {
        env.social.authoredId = "already-there"   // what my own history says about that time
        PostOutbox.send("hello", listOf(video), null, null, false, listOf("default"))
        until { PostOutbox.posts.value.isEmpty() }
        assertTrue("not written a second time", posts().isEmpty())
    }

    @Test fun a_file_that_is_gone_is_asked_about_and_the_rest_goes_when_its_author_says_so() {
        val p = PostOutbox.send("hello", listOf(token()), null, null, false, listOf("default"))
        until { PostOutbox.posts.value.single().hold == OutgoingPost.Hold.MISSING }
        PostOutbox.resume()
        assertTrue(posts().isEmpty())
        PostOutbox.goOn(p.id)
        until { PostOutbox.posts.value.isEmpty() }
        assertEquals(1, posts().size)
    }

    @Test fun a_video_that_cannot_be_made_smaller_is_never_sent_at_full_size_unasked() {
        var full = 0
        PostOutbox.prepare = { _, post, _, _, _ -> if (post?.fullSize == true) { full++; Prepared.Ready(listOf(video)) } else Prepared.TooLarge }
        val t = token(); keep(t)
        val p = PostOutbox.send("hello", listOf(t), null, null, false, listOf("default"))
        until { PostOutbox.posts.value.single().hold == OutgoingPost.Hold.FULL_SIZE }
        assertTrue(posts().isEmpty() && full == 0)
        PostOutbox.goOn(p.id, fullSize = true)
        until { PostOutbox.posts.value.isEmpty() }
        assertEquals(1, full); assertEquals(1, posts().size)
    }

    @Test fun several_circles_get_it_once_each_and_a_circle_that_is_gone_is_skipped() {
        PostOutbox.send("hello", listOf(video), null, null, false, listOf("default", "gone", "two"))
        until { PostOutbox.posts.value.isEmpty() }
        assertEquals(listOf("default", "two"), posts().map { it.circleId })
    }

    @Test fun a_discarded_post_takes_its_file_along_and_what_lands_late_goes_nowhere() {
        val t = token(); keep(t)
        val p = PostOutbox.send("no, wait", listOf(t), null, null, false, listOf("default"))
        until { started == 1 }
        PostOutbox.discard(p.id)
        gate.complete(Unit)
        runBlocking { kotlinx.coroutines.delay(200) }
        assertTrue(posts().isEmpty() && PostOutbox.posts.value.isEmpty())
        assertNull(PostingFiles(root).source(t))
    }

    /** "This video couldn't be made smaller" is no answer to taking it back, and the next post must not wait for it. */
    @Test fun discarded_while_it_is_made_smaller_it_stops_asks_nothing_and_lets_the_next_one_in() {
        var stoppedEarly = false
        val first = token(); keep(first)
        PostOutbox.prepare = { _, _, _, _, stopped ->
            started++
            if (started == 1) { withTimeout(10_000) { while (!stopped()) yield() }; stoppedEarly = true; Prepared.TooLarge }
            else Prepared.Ready(listOf(video))
        }
        val p = PostOutbox.send("no, wait", listOf(first), null, null, false, listOf("default"))
        until { started == 1 }
        PostOutbox.discard(p.id)
        val next = token(); keep(next)
        PostOutbox.send("this one", listOf(next), null, null, false, listOf("default"))
        until { PostOutbox.posts.value.isEmpty() && posts().size == 1 }
        assertTrue(stoppedEarly && PostOutbox.failed.isEmpty())
        assertNull(PostingFiles(root).source(first))
        assertFalse(File(root, first.removePrefix(PendingAttachment.PREFIX)).exists())
    }

    @Test fun taken_back_from_the_circles_it_had_already_reached() {
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u), CircleInfoFfi("two", "Two", 2u))
        val t = token(); keep(t)
        val p = PostOutbox.send("hello", listOf(t), null, null, false, listOf("default", "two"))
        until { started == 1 }
        // As after a kill between the two circles.
        PostOutbox.posts.value = listOf(p.copy(targets = p.targets.map { if (it.circleId == "default") it.copy(done = true, eventId = "ev1") else it }))
        PostOutbox.discard(p.id)
        until { env.social.authored.any { it.verb == "unsend" } }
        assertTrue(posts().isEmpty() && PostOutbox.posts.value.isEmpty())
        gate.complete(Unit)
    }

    @Test fun drafts_that_were_never_sent_are_cleared_at_the_next_start_and_a_strange_name_is_no_path() {
        val t = token(); keep(t)
        restart()
        assertNull(PostingFiles(root).source(t))
        assertNull(PostingFiles(root).place(PendingAttachment.PREFIX + "../../databases", true) { it.write(1) })
    }
}

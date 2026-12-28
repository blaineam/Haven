package com.blaineam.haven.core

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.haven_ffi.CircleInfoFfi

/**
 * What happens AFTER the engine accepts something I authored: persist, hand it to the relay mailbox with retry until
 * it lands, wake the members' push tokens and my own other devices, and keep the composer pill's progress honest.
 */
class HavenNetAuthorFlowTest {
    private val env = NetEnv()
    private val peer = "c3".repeat(32)

    @Before fun setUp() {
        TestAnnouncePolicy.install()
        env.up()
        CircleSettings.init(env.ctx)
        HiddenStore.init(env.ctx)
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u))
        env.social.members["default"] = listOf(peer)
        env.social.authoredId = "post-1"
        HavenNet.contacts.add(Contact(peer, "Pat", "v"))
    }
    @After fun tearDown() { env.down() }

    private fun until(cond: () -> Boolean) = runBlocking { withTimeout(15_000) { while (!cond()) yield() } }
    private fun landed(envelope: ByteArray) = env.relay.store.containsKey(HavenKeys.mailboxKey("default", envelope))
    private fun pushes() = env.relay.hits.filter { it.method == "POST" && it.path == "/notify" }.map { JSONObject(String(it.body)) }

    @Test fun a_post_is_saved_uploaded_to_the_relay_and_pushed_to_members_and_my_other_devices() {
        env.social.authorOk = "ENV-post".toByteArray()
        env.social.exported = byteArrayOf(4, 2)
        HavenNet.post("default", "hello circle")
        assertEquals("post", env.social.authored.single().verb)
        assertEquals("hello circle", env.social.authored.single().body)
        assertArrayEquals("the engine state is saved before anything leaves the device", byteArrayOf(4, 2), HavenNet.savedStateForTest())
        until { landed("ENV-post".toByteArray()) }
        until { pushes().any { it.optString("nodeId") == peer } && pushes().any { it.optString("nodeId") == env.me } }
        val own = pushes().first { it.optString("nodeId") == env.me }
        assertTrue("a silent wake for my own pocketed devices", own.optBoolean("silent"))
        assertEquals(java.util.Base64.getEncoder().encodeToString("ENV-post".toByteArray()), own.optString("event").replace("\n", ""))
    }

    @Test fun the_epoch_head_rides_along_with_the_event() {
        env.social.authorOk = "ENV-head".toByteArray()
        env.social.epochHeads["default"] = listOf("HEAD-1".toByteArray())
        HavenNet.post("default", "with a head")
        until { landed("ENV-head".toByteArray()) && landed("HEAD-1".toByteArray()) }
    }

    @Test fun a_blank_post_is_never_authored_and_a_refused_one_goes_nowhere() {
        HavenNet.post("default", "   ")
        assertTrue(env.social.authored.isEmpty())
        HavenNet.post("default", "refused by the engine")   // authorOk unset: the engine throws
        assertTrue(env.relay.hits.none { it.method == "PUT" })
    }

    // ---- what no relay has taken yet ----------------------------------------------------------------

    private fun outbox() = NetEnv.call("getOutbox") as EventOutbox
    private fun relayIsBack() {
        env.relay.forceStatus = null
        // and its two minutes of being left alone after a failure are over
        (NetEnv.field("relayHealth").get(HavenNet) as MutableMap<*, *>).clear()
        (NetEnv.field("httpUrlBad").get(HavenNet) as MutableMap<*, *>).clear()
    }
    private fun waiting() = outbox().list().map { String(it.env) }

    @Test fun a_post_no_relay_took_is_kept_on_disk_until_one_has_it() {
        env.social.authorOk = "ENV-kept".toByteArray()
        env.relay.forceStatus = 500
        HavenNet.post("default", "offline")
        assertEquals(listOf("ENV-kept"), waiting())
        until { env.relay.hits.any { it.method == "PUT" } }   // the first try has been turned down
        relayIsBack()
        env.social.authorOk = "ENV-taken".toByteArray()
        HavenNet.post("default", "online again")
        until { landed("ENV-taken".toByteArray()) && "ENV-taken" !in waiting() }
        assertEquals("the first one's live retries still have it", listOf("ENV-kept"), waiting())
    }

    @Test fun after_the_app_was_closed_the_post_goes_out_with_its_keys_first() {
        val group = "dm:" + (1..6).joinToString("-") { "%02x".format(it).repeat(32) }
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u), CircleInfoFfi(group, "Six", 6u))
        env.social.epochHeads["default"] = listOf("HEAD-late".toByteArray())
        outbox().put(HavenKeys.mailboxKey("default", "ENV-late".toByteArray()), "default", "ENV-late".toByteArray())
        outbox().put(HavenKeys.mailboxKey(group, "ENV-group".toByteArray()), group, "ENV-group".toByteArray())
        outbox().put(HavenKeys.mailboxKey("gone", "ENV-gone".toByteArray()), "gone", "ENV-gone".toByteArray())
        env.relay.forceStatus = 500
        runBlocking { HavenNet.drainOutbox() }
        assertEquals("still nowhere to put them; a circle since left is dropped", setOf("ENV-late", "ENV-group"), waiting().toSet())
        relayIsBack()
        runBlocking { HavenNet.drainOutbox() }
        assertTrue(landed("ENV-late".toByteArray()) && landed("HEAD-late".toByteArray()))
        assertTrue(env.relay.store.containsKey(HavenKeys.mailboxKey(group, "ENV-group".toByteArray())))
        assertTrue(waiting().isEmpty())
    }

    @Test fun the_outbox_reads_back_what_it_was_given_and_forgets_only_what_is_old() {
        val box = EventOutbox(java.io.File(env.ctx.filesDir, "box"))
        assertTrue(box.list().isEmpty())
        val bytes = ByteArray(300) { it.toByte() }
        (0 until 500).forEach { box.put("k/$it", "c$it", bytes) }
        assertEquals("nothing is dropped for being too many", 500, box.list().size)
        val e = box.list().first { it.key == "k/7" }
        assertEquals("c7", e.circleId); assertArrayEquals(bytes, e.env)
        java.io.File(env.ctx.filesDir, "box/junk").writeBytes(byteArrayOf(1))
        assertEquals(500, box.list().size)
        box.remove("k/7")
        assertEquals(499, box.list().size)
        assertTrue(box.list(System.currentTimeMillis() + EventOutbox.KEEP_MS + 60_000).isEmpty())
        box.clear()
        assertTrue(box.list().isEmpty())
    }

    @Test fun while_no_relay_takes_the_event_the_composer_pill_stays_pending() {
        env.social.authorOk = "ENV-stuck".toByteArray()
        env.relay.forceStatus = 500
        HavenNet.post("default", "will retry")
        until { HavenNet.authoredUploads.value.pending("default") >= 1 }
        assertEquals("still waiting on a mailbox, not silently dropped", 1, HavenNet.authoredUploads.value.pending("default"))
        assertFalse(landed("ENV-stuck".toByteArray()))
    }

    @Test fun every_author_verb_hands_its_envelope_to_the_relay() {
        val cases = listOf<Pair<String, () -> Unit>>(
            "ENV-react" to { HavenNet.react("default", "p1", "👍") },
            "ENV-unreact" to { HavenNet.unreact("default", "p1", "👍") },
            "ENV-comment" to { HavenNet.comment("default", "p1", "nice") },
            "ENV-edit" to { HavenNet.editPostFull("default", "p1", "edited", emptyList(), null, false) },
            "ENV-unsend" to { HavenNet.unsendPost("default", "p1") },
            "ENV-story" to { HavenNet.postStory("a story", null) },
        )
        for ((name, act) in cases) {
            env.social.authorOk = name.toByteArray()
            act()
            until { landed(name.toByteArray()) }
        }
        assertEquals(listOf("react", "unreact", "comment", "edit", "unsend", "story"), env.social.authored.map { it.verb })
    }

    @Test fun an_unsend_wakes_friends_without_a_banner() {
        env.social.authorOk = "ENV-unsend".toByteArray()
        HavenNet.unsendPost("default", "p1")
        until { landed("ENV-unsend".toByteArray()) }
        until { pushes().isNotEmpty() }
        assertTrue("retracting is no news", pushes().all { it.optBoolean("silent") })
    }

    @Test fun a_comment_taken_back_leaves_the_composer_pill() {
        env.relay.forceStatus = 500
        env.social.authorOk = "ENV-gif".toByteArray()
        val gif = LocalMedia.store("default", ByteArray(3000) { (it % 201).toByte() })
        val both = LocalMedia.store("default", ByteArray(3000) { (it % 199).toByte() })
        fun comment(id: String, media: List<String>) = uniffi.haven_ffi.FeedCommentFfi(id, "bbbbbbbb", true, 2uL, "", media, false, false, emptyList())
        fun feed(vararg c: uniffi.haven_ffi.FeedCommentFfi) = listOf(uniffi.haven_ffi.FeedItemFfi(
            "p1", "aaaaaaaa", false, 1uL, "post", emptyList(), null, false, false, false, false, c.toList(), emptyList(), null))
        HavenNet.comment("default", "p1", "", listOf(gif, both))
        until { HavenNet.authoredUploads.value.mediaPending("default") == 2 }
        env.social.feeds["default"] = feed(comment("c1", listOf(gif, both)), comment("c2", listOf(both)))
        env.social.onAuthor = { env.social.feeds["default"] = feed(comment("c2", listOf(both))) }
        HavenNet.unsendPost("default", "c1")
        until { HavenNet.authoredUploads.value.mediaPending("default") == 1 }   // the other comment still needs `both`
    }

    @Test fun a_blank_comment_or_story_is_ignored() {
        env.social.authorOk = "x".toByteArray()
        HavenNet.comment("default", "p1", "")
        HavenNet.postStory("", null)
        assertTrue(env.social.authored.isEmpty())
    }

    @Test fun an_imported_post_is_authored_silently_with_its_original_date() {
        env.social.authorOk = "ENV-import".toByteArray()
        HavenNet.postImported("default", "from 2019", createdAt = 1_560_000_000_000uL)
        assertEquals("post", env.social.authored.single().verb)
        until { landed("ENV-import".toByteArray()) }
        until { pushes().isNotEmpty() }
        assertTrue("no banner for a back-catalogue: every wake is bannerless", pushes().all { it.optBoolean("silent") })
    }

    @Test fun a_blank_import_is_ignored() {
        HavenNet.postImported("default", " ", createdAt = 1uL)
        assertTrue(env.social.authored.isEmpty())
    }

    @Test fun a_report_hides_the_post_locally_and_broadcasts() {
        env.social.authorOk = "ENV-report".toByteArray()
        assertNull("the author could not be resolved from the log", HavenNet.report("default", "qa-report-target", "spam", "ad"))
        assertTrue(HiddenStore.isHidden("qa-report-target"))
        until { landed("ENV-report".toByteArray()) }
    }

    @Test fun a_dm_goes_out_like_a_post_and_replying_to_a_story_opens_the_thread_first() {
        env.social.authorOk = "ENV-dm".toByteArray()
        val dm = HavenNet.dmCircleId(peer)
        val dmEnv = "ENV-dm".toByteArray()
        HavenNet.sendDm(dm, "hi there")
        assertEquals("hi there", env.social.authored.single().body)
        until { env.relay.store.containsKey(HavenKeys.mailboxKey(dm, dmEnv)) }
        env.social.authored.clear()
        val opened = HavenNet.replyToStory(peer.take(8), null, "love it", storyPostId = "s1")
        assertEquals(dm, opened)
        assertTrue(env.social.authored.single().body.startsWith("love it"))
        assertNull("not a contact: no thread", HavenNet.replyToStory("eeeeeeee", null, "x"))
    }

    @Test fun messaging_an_author_about_a_post_stages_a_draft_and_sends_nothing() {
        val dm = HavenNet.messageAuthor(peer.take(8), "default", "p1")
        assertEquals(HavenNet.dmCircleId(peer), dm)
        assertEquals(dm, DmDrafts.openThread.value)
        assertTrue(env.social.authored.isEmpty())
        assertNull(HavenNet.messageAuthor("eeeeeeee", "default", "p1"))
    }
}

package com.blaineam.haven.core

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.haven_ffi.CircleInfoFfi
import java.io.File
import java.security.MessageDigest

/** A video post reaches friends only once they can play it: what HavenNet sends while it waits, what it
 *  sends on release, and what a friend who is right here is given. */
class HavenNetHeldPostTest {
    private val env = NetEnv()
    private val peer = "c3".repeat(32)
    private val plain = ByteArray(70_000) { (it * 13 % 251).toByte() }   // three 32 KB chunks
    private val tag = "HVE1".toByteArray()
    private val video = "vid_" + MessageDigest.getInstance("SHA-256").digest(plain).joinToString("") { "%02x".format(it) }
    private val envelope = "ENV-video".toByteArray()

    /** A friend on the nearby link: records every frame targeted at an account. */
    private class FakeLink : NearbyLink {
        @Volatile var connected: Set<String> = emptySet()
        val sent = java.util.concurrent.CopyOnWriteArrayList<Pair<String, ByteArray>>()
        override fun isConnected(accountHex: String) = accountHex in connected
        override suspend fun sendTo(accountHex: String, frame: ByteArray): Boolean {
            if (accountHex !in connected) return false
            sent += accountHex to frame
            return true
        }
        fun to(account: String) = sent.filter { it.first == account }.map { it.second }
    }

    @Before fun setUp() {
        env.up()
        CircleSettings.init(env.ctx)
        HiddenStore.init(env.ctx)
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u))
        env.social.members["default"] = listOf(peer)
        env.social.authoredId = "post-1"
        env.social.authorOk = envelope
        env.social.epochHeads["default"] = listOf("HEAD-1".toByteArray())
        HavenNet.contacts.add(Contact(peer, "Pat", "v"))
    }
    @After fun tearDown() { HavenNet.nearbyLink = NearbyTransport; AlertHold.holdMs = AlertHold.HOLD_MS; env.down() }

    private fun until(cond: () -> Boolean) = runBlocking { withTimeout(15_000) { while (!cond()) yield() } }
    private fun landed(e: ByteArray) = env.relay.store.containsKey(HavenKeys.mailboxKey("default", e))
    private fun pushesTo(node: String) = env.relay.hits.filter { it.method == "POST" && it.path == "/notify" }
        .map { JSONObject(String(it.body)) }.filter { it.optString("nodeId") == node }
    private fun confirmUpload() = NetEnv.call("markBackedUp", env.relayHex, video)

    @Test fun a_video_post_goes_to_my_devices_only_until_a_friend_can_play_it() {
        HavenNet.post("default", "watch this", listOf(video))
        assertEquals(listOf("post-1"), HeldPostStore.ids())
        assertEquals(listOf("post-1"), env.social.heldLists.last())
        until { landed("HEAD-1".toByteArray()) && pushesTo(env.me).isNotEmpty() }
        HavenNet.releaseWatchablePosts()
        env.settle()
        assertFalse("the post is not in the mailbox", landed(envelope))
        assertTrue("no friend is woken", pushesTo(peer).isEmpty())
    }

    @Test fun once_the_video_is_on_the_circles_relay_friends_get_it_once_with_a_banner() {
        env.social.sealCall = { _, _, d -> d }
        HavenNet.post("default", "watch this", listOf(video))
        confirmUpload()
        HavenNet.releaseWatchablePosts()
        HavenNet.releaseWatchablePosts()
        assertTrue(HeldPostStore.items.isEmpty())
        assertEquals(emptyList<String>(), env.social.heldLists.last())
        until { landed(envelope) && pushesTo(peer).isNotEmpty() }
        assertEquals(1, pushesTo(peer).size)
    }

    @Test fun a_circle_that_lost_its_relay_releases_the_post() {
        HavenNet.post("default", "watch this", listOf(video))
        assertEquals(1, HeldPostStore.items.size)
        env.entries().clear()
        HavenNet.setDefaultRelay(null)
        HavenNet.releaseWatchablePosts()
        assertTrue(HeldPostStore.items.isEmpty())
        until { pushesTo(peer).isNotEmpty() }
    }

    @Test fun a_photo_post_or_an_already_uploaded_video_is_never_held() {
        HavenNet.post("default", "photo", listOf("img_" + "aa".repeat(32)))
        confirmUpload()
        HavenNet.post("default", "again", listOf(video))
        assertTrue(HeldPostStore.items.isEmpty())
        until { pushesTo(peer).isNotEmpty() }
    }

    @Test fun a_story_and_a_dm_with_a_video_are_held_too() {
        HavenNet.postStory("clip", video)
        assertTrue(HeldPostStore.items.single().story)
        HeldPostStore.wipe()
        HavenNet.sendDm("default", "", listOf(video))
        assertFalse(HeldPostStore.items.single().story)
    }

    @Test fun unsending_a_held_post_drops_the_hold_without_announcing_it() {
        HavenNet.post("default", "oops", listOf(video))
        env.social.authorOk = "ENV-unsend".toByteArray()
        HavenNet.unsendPost("default", "post-1")
        assertTrue(HeldPostStore.items.isEmpty())
        confirmUpload()
        HavenNet.releaseWatchablePosts()
        until { landed("ENV-unsend".toByteArray()) }
        assertFalse(landed(envelope))
    }

    @Test fun a_friend_who_is_right_here_gets_the_whole_video_then_the_keys_then_the_post() {
        env.social.sealPeer = { _, d -> byteArrayOf(7) + d }
        env.social.openFile = { _, s, o ->
            val b = File(s).readBytes()
            if (b.size >= 4 && b.copyOf(4).contentEquals(tag)) { File(o).writeBytes(b.copyOfRange(4, b.size)); true } else false
        }
        env.social.openMedia = { _, b -> if (b.size >= 4 && b.copyOf(4).contentEquals(tag)) b.copyOfRange(4, b.size) else null }
        env.relay.forceStatus = 500   // the upload cannot land, so the post stays held
        assertTrue(LocalMedia.writeRawSealed(video, tag + plain))
        val stranger = "e7".repeat(32)
        val link = FakeLink().apply { connected = setOf(peer, stranger) }
        HavenNet.nearbyLink = link
        HavenNet.post("default", "here", listOf(video))
        fun events() = link.to(peer).filter { it[0].toInt() == Wire.EVENT }
        until { events().size == 2 }
        val types = link.to(peer).map { it[0].toInt() }
        assertEquals(listOf(Wire.MEDIA_CHUNK, Wire.MEDIA_CHUNK, Wire.MEDIA_CHUNK, Wire.EVENT, Wire.EVENT), types)
        assertTrue(events()[0].contentEquals(Wire.frame(Wire.EVENT, Wire.eventPayload("default", "HEAD-1".toByteArray()))))
        assertTrue(events()[1].contentEquals(Wire.frame(Wire.EVENT, Wire.eventPayload("default", envelope))))
        assertTrue("nobody else is sent anything", link.to(stranger).isEmpty())
        HavenNet.releaseWatchablePosts()   // still held: sent once per friend
        val ledger = NetEnv.field("heldNearby").get(HavenNet) as HeldNearby.Ledger
        assertFalse("claimed, so no second send was started", ledger.claim("post-1", peer))
        assertEquals(5, link.to(peer).size)
        assertTrue(pushesTo(peer).isEmpty())
    }

    // ---- the alert waits for the content ----------------------------------------------------------------

    @Test fun a_reaction_wakes_nobody_until_it_is_in_the_mailbox_and_the_banner_says_where() {
        env.social.sealNotification = { _, d -> d }
        val key = HavenKeys.mailboxKey("default", envelope)
        env.relay.putStatus[key] = 500
        HavenNet.react("default", "post-9", "\u2764")
        until { env.relay.hits.any { it.method == "PUT" && it.path.contains(key.substringAfterLast('/')) } }
        val refused = env.relay.hits.size
        // The relay takes it on the next try (the retry timer is 5 s; the door is parked, so forgive it).
        env.relay.putStatus.clear()
        (NetEnv.field("httpUrlBad").get(HavenNet) as MutableMap<*, *>).clear()
        (NetEnv.field("relayHealth").get(HavenNet) as MutableMap<*, *>).clear()
        until { pushesTo(peer).isNotEmpty() }
        val hits = env.relay.hits.toList()
        val stored = hits.indices.first { it >= refused && hits[it].method == "PUT" && hits[it].path.contains(key.substringAfterLast('/')) }
        val alert = hits.indexOfFirst { it.path == "/notify" && JSONObject(String(it.body)).optString("nodeId") == peer }
        assertTrue("the alert left after the relay took the reaction", alert > stored)
        assertTrue(landed(envelope))
        val banner = JSONObject(String(java.util.Base64.getDecoder().decode(pushesTo(peer).single().getString("ciphertext"))))
        assertEquals("react", banner.getString("k"))
        assertEquals("post-9", banner.getString("p"))
        assertEquals("an iPhone fetches it before the banner shows", key, banner.getString("mk"))
    }

    @Test fun an_event_no_relay_ever_takes_still_alerts_once_the_wait_is_spent() {
        AlertHold.holdMs = 1_500
        env.social.sealNotification = { _, d -> d }
        env.relay.putStatus[HavenKeys.mailboxKey("default", envelope)] = 500
        val t0 = System.currentTimeMillis()
        HavenNet.react("default", "post-9", "\u2764")
        until { pushesTo(peer).isNotEmpty() }
        assertTrue("only after the wait", System.currentTimeMillis() - t0 >= 1_400)
        assertFalse(landed(envelope))
    }
}

package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.haven_ffi.CircleInfoFfi
import uniffi.haven_ffi.FeedItemFfi
import java.net.ServerSocket
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking

/**
 * A phone that has fallen behind opens the app on a slow connection (8 Mbit/s, 120 ms): older videos it
 * never got, its own video still going up, a second relay that is away, and new posts from an iPhone. The
 * posts must show within 5 seconds, their pictures right after, and the video that is on screen within 30.
 *
 * The iPhone's posts are as iPhones send them now: a poster, the entry that lists a video's pieces (an app
 * that does not play from it has to pass it by), and a file cut into parts of different sizes.
 */
class HavenNetFriendPhoneTest {
    private val env = NetEnv()
    private val peer = "c3".repeat(32)
    private val seal = "SEALED:".toByteArray()
    private val feed = java.util.concurrent.CopyOnWriteArrayList<FeedItemFfi>()
    private val now = System.currentTimeMillis()
    private val seed = AtomicInteger()
    private var away: ServerSocket? = null
    /** Held on to: a socket nobody refers to is closed with the next garbage collection, which is an answer. */
    private val silent = java.util.concurrent.CopyOnWriteArrayList<java.net.Socket>()

    @Before fun setUp() {
        env.up()
        env.social.circleList = listOf(CircleInfoFfi("default", "Home", 2u))
        env.social.members["default"] = listOf(peer)
        env.social.exported = byteArrayOf(7)
        env.social.sealMedia = { _, d -> seal + d }
        env.social.openMedia = { _, s -> if (s.size > seal.size && s.copyOf(seal.size).contentEquals(seal)) s.copyOfRange(seal.size, s.size) else null }
        env.social.sealCall = { _, _, d -> byteArrayOf(9) + d }
        env.social.feeds["default"] = feed
        HavenNet.contacts.add(Contact(peer, "Pat", "v"))
    }
    @After fun tearDown() { away?.close(); silent.forEach { runCatching { it.close() } }; env.down() }

    /** [bytes] of media on the relay, whole when small, else in [parts] of different sizes behind a manifest. */
    private fun onRelay(kind: String, bytes: Int, parts: List<Int> = emptyList()): Pair<String, ByteArray> {
        val plain = ByteArray(bytes).also { java.util.Random(seed.incrementAndGet().toLong()).nextBytes(it) }
        val ref = kind + MessageDigest.getInstance("SHA-256").digest(plain).joinToString("") { "%02x".format(it) }
        val sealed = seal + plain
        if (parts.isEmpty()) env.relay.store["haven/media/$ref"] = sealed
        else {
            val sizes = ArrayList<Int>()
            var left = sealed.size; var i = 0
            while (left > 0) { val n = minOf(left, parts[i++ % parts.size]); sizes += n; left -= n }
            var at = 0
            sizes.forEachIndexed { k, n -> env.relay.store["haven/media/$ref.p/$k"] = sealed.copyOfRange(at, at + n); at += n }
            env.relay.store["haven/media/$ref"] = HavenKeys.makeManifest(sizes)
        }
        return ref to sealed
    }

    private fun item(id: String, media: List<String>, at: Long) =
        FeedItemFfi(id, peer.take(8), false, at.toULong(), "hello", media, null, false, false, false, false, emptyList(), emptyList(), null)

    private fun asked(ref: String) = env.relay.hits.any { it.path.contains(ref) }

    private fun within(ms: Long, since: Long, what: String, cond: () -> Boolean): Long {
        while (!cond()) {
            assertTrue("$what took more than ${ms / 1000} seconds; the relay was asked: " + env.relay.hits.takeLast(12).map { it.method + " " + it.path.takeLast(24) }, System.currentTimeMillis() - since < ms)
            runBlocking { delay(20) }
        }
        return System.currentTimeMillis() - since
    }

    /** What the phone already had: posts of the last days whose videos never came, and a video of its own. */
    private fun behind() {
        val varied = listOf(3_000_000, 900_000, 2_200_000)
        for (i in 6 downTo 1) feed +=   // the engine's feed is oldest first
             item("old$i", listOf(onRelay("vid_", 6_000_000, varied).first), now - i * 12L * 3600 * 1000)
        val mine = LocalMedia.store("default", ByteArray(12_000_000).also { java.util.Random(99).nextBytes(it) })
        NetEnv.call("enqueueBackup", "default", mine, false, true, true)
    }

    /** The circle's other relay, asked first, takes the connection and never says anything. */
    private fun aSilentRelayFirst() {
        away = ServerSocket(0).also { s -> thread(isDaemon = true) { runCatching { while (true) silent += s.accept() } } }
        val gone = "cd".repeat(32)
        env.entries()[gone] = HavenNet.RelayEntry(gone, "away", true, 0, false,
            httpUrls = listOf("http://127.0.0.1:${away!!.localPort}"), httpToken = env.token)
        env.bindCircleRelay("default", gone); env.bindCircleRelay("default")
    }

    @Test fun posts_from_an_iphone_load_on_a_phone_that_fell_behind_on_a_slow_connection() {
        behind()
        aSilentRelayFirst()

        // Sent from the iPhone meanwhile.
        val (poster, _) = onRelay("img_", 40_000)
        val (video, sealedVideo) = onRelay("vid_", 7_000_000, listOf(524_288, 1_048_576, 2_097_152, 700_000))
        val pieces = "poster:$video,7000000,524288,${"A".repeat(22 * 14)}:$poster"
        val (photo, _) = onRelay("img_", 350_000)
        val (thumb, _) = onRelay("img_", 20_000)
        val sent = LinkedHashMap<String, FeedItemFfi>()
        sent["video-post"] = item("new1", listOf(MediaVariants.posterMarker(video, poster), pieces, video), now)
        sent["photo-post"] = item("new2", listOf(photo, MediaVariants.thumbMarker(photo, thumb)), now)
        for (i in 1..60) sent["text-$i"] = item("t$i", emptyList(), now - i * 60_000L)
        env.social.receiveFn = { _, e -> sent[String(e)]?.let { feed += it; true } ?: false }
        for (k in sent.keys) env.relay.store[HavenKeys.mailboxKey("default", k.toByteArray())] = k.toByteArray()

        env.relay.link = FakeRelayServer.Link(latencyMs = 120, bytesPerSecond = 1_000_000)
        val shown = HavenNet.feedVersion.value
        val start = System.currentTimeMillis()
        val app = thread(isDaemon = true) { runCatching { HavenNet.requestMissingMedia(); runBlocking { HavenNet.pollMailbox() } } }
        val posts = within(5_000, start, "showing the new posts") {
            feed.any { it.id == "new1" } && feed.any { it.id == "new2" } && HavenNet.feedVersion.value > shown
        }
        // The feed draws them, the video's tile first.
        for (r in listOf(photo, video)) HavenNet.requestMediaOnView("default", r)
        val stills = within(10_000, start, "the pictures") { LocalMedia.has(poster) && LocalMedia.has(thumb) }
        val pictures = within(15_000, start, "the photo") { LocalMedia.has(photo) }
        val playable = within(30_000, start, "the video on screen") { LocalMedia.has(video) }
        assertArrayEquals("whole, and put together in order", sealedVideo, LocalMedia.rawSealed(video))
        assertTrue("the entry about its pieces is nothing to fetch", env.relay.hits.none { it.path.contains(",524288,") || it.path.contains("poster") })
        println("FRIEND posts=$posts stills=$stills photo=$pictures video=$playable ms")
        app.interrupt()
    }

    @Test fun a_relay_that_says_nothing_is_not_waited_for_when_another_has_the_photo() {
        aSilentRelayFirst()
        val (first, _) = onRelay("img_", 50_000)
        val (next, _) = onRelay("img_", 60_000)
        feed += item("p1", listOf(first), now); feed += item("p2", listOf(next), now)
        val start = System.currentTimeMillis()
        HavenNet.requestMediaOnView("default", first)
        within(5_000, start, "a photo when nothing is known of either relay yet") { LocalMedia.has(first) }
        val then = System.currentTimeMillis()
        HavenNet.requestMediaOnView("default", next)
        within(3_000, then, "a photo once one of them has answered") { LocalMedia.has(next) }
    }

    @Test fun a_slow_relay_that_alone_has_the_photo_is_still_given_its_time() {
        // The other one answers at once and does not have it; this one takes longer than the first wait.
        val quick = FakeRelayServer().start()
        val other = "ef".repeat(32)
        env.entries()[other] = HavenNet.RelayEntry(other, "quick", true, 0, false, httpUrls = listOf(quick.base), httpToken = env.token)
        env.bindCircleRelay("default"); env.bindCircleRelay("default", other)
        val (photo, _) = onRelay("img_", 30_000)
        env.relay.link = FakeRelayServer.Link(latencyMs = RelayDoor.QUIET_MS + 1_000, bytesPerSecond = 1_000_000)
        try { assertTrue(NetEnv.call("fetchAndAccept", "default", photo) as Boolean) } finally { quick.stop() }
    }

    @Test fun one_file_the_relay_never_answers_for_holds_nothing_else_up() {
        val (stuck, _) = onRelay("vid_", 500_000)
        val (fine, _) = onRelay("img_", 50_000)
        env.relay.getGate["haven/media/$stuck"] = java.util.concurrent.CountDownLatch(1)
        feed += item("p1", listOf(stuck), now); feed += item("p2", listOf(fine), now)
        val start = System.currentTimeMillis()
        HavenNet.requestMediaOnView("default", stuck)
        within(5_000, start, "asking for the first file") { asked(stuck) }
        HavenNet.requestMediaOnView("default", fine)
        within(5_000, start, "the photo behind a file that hangs") { LocalMedia.has(fine) }
        env.relay.getGate.remove("haven/media/$stuck")!!.countDown()
    }

    @Test fun a_photo_that_comes_on_screen_does_not_wait_for_the_backlog_it_was_already_in() {
        val (photo, _) = onRelay("img_", 200_000)
        feed += item("old9", listOf(photo), now - 9 * 3600_000L)   // oldest first, as the engine gives it
        for (i in 8 downTo 1) feed += item("old$i", listOf(onRelay("vid_", 4_000_000, listOf(1_000_000)).first), now - i * 3600_000L)
        env.relay.link = FakeRelayServer.Link(latencyMs = 60, bytesPerSecond = 1_000_000)
        val start = System.currentTimeMillis()
        HavenNet.requestMissingMedia()
        within(5_000, start, "starting on the backlog") { env.relay.hits.any { ".p/" in it.path } }
        HavenNet.requestMediaOnView("default", photo)
        within(5_000, start, "a photo that is on screen") { LocalMedia.has(photo) }
    }

    @Test fun a_request_the_network_repeated_is_signed_again_and_served() {
        val (photo, _) = onRelay("img_", 30_000)
        env.relay.getStatusOnce["haven/media/$photo"] = 401
        assertTrue(NetEnv.call("fetchAndAccept", "default", photo) as Boolean)
        assertTrue("not taken for a refusal", (NetEnv.field("refusedStreak").get(HavenNet) as Map<*, *>).isEmpty())
    }

    @Test fun a_busy_relay_is_asked_again_and_not_called_gone() {
        val (photo, _) = onRelay("img_", 30_000)
        env.relay.getStatusOnce["haven/media/$photo"] = 503
        assertTrue(NetEnv.call("fetchAndAccept", "default", photo) as Boolean)
        assertTrue((NetEnv.field("httpUrlBad").get(HavenNet) as Map<*, *>).isEmpty())
    }

    @Test fun one_failed_request_does_not_stop_the_phone_asking_for_two_minutes() {
        val (photo, _) = onRelay("img_", 30_000)
        env.relay.forceStatus = 500   // the signal dips
        assertTrue(!(NetEnv.call("fetchAndAccept", "default", photo) as Boolean))
        env.relay.forceStatus = null
        val until = (NetEnv.field("httpUrlBad").get(HavenNet) as Map<*, *>)[env.relay.base] as Long
        assertTrue("seconds, not minutes: ${until - System.currentTimeMillis()} ms", until - System.currentTimeMillis() <= 5_000)
    }
}

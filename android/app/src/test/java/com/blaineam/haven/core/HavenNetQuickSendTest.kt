package com.blaineam.haven.core

import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket

/** How long a small post takes with a relay that is slow, silent or away (Jan 1, 2027: two minutes). Real sockets, real time. */
class HavenNetQuickSendTest {
    private val env = NetEnv()
    /** Takes a connection and never says a word. */
    private val silent = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
    private val other = "cd".repeat(32)

    @Before fun setUp() { env.up() }
    @After fun tearDown() { silent.close(); env.down() }

    private fun silentRelayFirst(circle: String = "default") {
        env.entries()[other] = HavenNet.RelayEntry(other, "away", true, 0, false, httpUrls = listOf("http://127.0.0.1:${silent.localPort}"), httpToken = "t")
        env.bindCircleRelay(circle, other); env.bindCircleRelay(circle)
    }
    private fun seconds(what: String, work: suspend () -> Boolean): Double {
        val t0 = System.nanoTime()
        assertTrue(what, runBlocking { work() })
        return ((System.nanoTime() - t0) / 1e9).also { println("SHARE $what: ${"%.1f".format(it)} s") }
    }
    private fun now(body: ByteArray) = suspend { HavenNet.uploadEvent("default", body, now = true) }

    @Test fun a_silent_relay_does_not_hold_up_a_post() {
        silentRelayFirst()
        val body = "small post".toByteArray()
        assertTrue(seconds("post, one relay silent", now(body)) < 5)
        assertArrayEquals(body, env.relay.store[HavenKeys.mailboxKey("default", body)])
    }

    @Test fun a_silent_relay_does_not_hold_up_a_photo() {
        silentRelayFirst()
        val ref = "img_0a0a0a0a0a0a0a0a"
        assertTrue(LocalMedia.writeRawSealed(ref, ByteArray(200_000) { (it % 251).toByte() }))
        assertTrue(seconds("photo, one relay silent", suspend { HavenNet.uploadMedia("default", ref, quick = true) }) < 8)
        assertEquals(200_000, env.relay.store["haven/media/$ref"]?.size)
        assertEquals("its marker went once", 1, env.relay.puts().count { it.path.contains("$ref.c/") })
    }

    @Test fun a_relay_that_failed_a_moment_ago_is_asked_all_the_same() {
        @Suppress("UNCHECKED_CAST")
        val bad = NetEnv.field("httpUrlBad").get(HavenNet) as MutableMap<String, Long>
        bad[env.relay.base] = System.currentTimeMillis() + 120_000
        assertFalse("upkeep leaves it alone", runBlocking { HavenNet.uploadEvent("default", "upkeep".toByteArray()) })
        assertTrue(seconds("post, its relay failed a moment ago", now("post".toByteArray())) < 5)
        assertFalse("and it is open again for the rest", bad.containsKey(env.relay.base))
    }

    @Test fun no_relay_at_all_is_known_in_seconds_and_nothing_counts_as_sent() {
        env.relay.stop()
        val t0 = System.nanoTime()
        assertFalse(runBlocking { HavenNet.uploadEvent("default", "nobody".toByteArray(), now = true) })
        assertTrue((System.nanoTime() - t0) / 1e9 < 13)
    }

    @Test fun a_healthy_relay_gets_it_once() {
        assertTrue(seconds("post, all well", now("once".toByteArray())) < 2)
        assertEquals(1, env.relay.puts().size)
    }
}

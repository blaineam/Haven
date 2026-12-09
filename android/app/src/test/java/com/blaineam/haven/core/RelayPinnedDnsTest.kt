package com.blaineam.haven.core

import java.net.InetAddress
import java.net.UnknownHostException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/** The resolver a relay connection is made with: it returns exactly the addresses it checked. */
class RelayPinnedDnsTest {
    @Before fun policy() = TestAnnouncePolicy.install()

    private fun ip(s: String) = InetAddress.getByName(s)

    @Test fun theConnectionGetsExactlyTheAddressesThatWereChecked() {
        val dns = RelayPinnedDns(ownerTrusted = { false }, resolve = { listOf(ip("93.184.216.34"), ip("93.184.216.35")) })
        assertEquals(listOf(ip("93.184.216.34"), ip("93.184.216.35")), dns.lookup("relay.example.org"))
    }

    @Test fun aNameThatAnswersPublicFirstAndPrivateLaterIsCheckedAgainOnEveryLookup() {
        // DNS rebinding: the first answer is public, the next one is the local network. Each lookup is its own
        // check, and the connection uses the answer it checked, never a later one.
        val answers = ArrayDeque(listOf(listOf(ip("93.184.216.34")), listOf(ip("192.168.1.5")), listOf(ip("127.0.0.1"))))
        val dns = RelayPinnedDns(ownerTrusted = { false }, resolve = { answers.removeFirst() })
        assertEquals(listOf(ip("93.184.216.34")), dns.lookup("relay.example.org"))
        for (h in 1..2) try { dns.lookup("relay.example.org"); fail("answer $h must be refused") } catch (_: UnknownHostException) {}
    }

    @Test fun oneBadAnswerAmongGoodOnesRefusesTheName() {
        val dns = RelayPinnedDns(ownerTrusted = { false }, resolve = { listOf(ip("93.184.216.34"), ip("169.254.169.254")) })
        try { dns.lookup("relay.example.org"); fail("a metadata address among the answers refuses the name") } catch (_: UnknownHostException) {}
    }

    @Test fun anOwnersRelayMayAnswerOnTheLocalNetworkButNeverAtLoopbackOrMetadata() {
        val lan = RelayPinnedDns(ownerTrusted = { it == "nas.example.org" }, resolve = { listOf(ip("192.168.1.5")) })
        assertEquals(listOf(ip("192.168.1.5")), lan.lookup("nas.example.org"))
        try { lan.lookup("other.example.org"); fail("a name the owner did not add may not") } catch (_: UnknownHostException) {}
        val loop = RelayPinnedDns(ownerTrusted = { true }, resolve = { listOf(ip("169.254.169.254")) })
        try { loop.lookup("nas.example.org"); fail("metadata is never allowed") } catch (_: UnknownHostException) {}
    }

    @Test fun anEmptyAnswerIsAFailure() {
        try { RelayPinnedDns(ownerTrusted = { false }, resolve = { emptyList() }).lookup("relay.example.org"); fail() } catch (_: UnknownHostException) {}
    }

    @Test fun aRelayConnectionDoesNotFollowARedirect() {
        val hitB = java.util.concurrent.atomic.AtomicInteger()
        val b = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        b.createContext("/") { ex -> hitB.incrementAndGet(); ex.sendResponseHeaders(200, -1); ex.close() }
        b.start()
        val a = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        a.createContext("/") { ex ->
            ex.responseHeaders.add("Location", "http://127.0.0.1:${b.address.port}/elsewhere")
            ex.sendResponseHeaders(302, -1); ex.close()
        }
        a.start()
        try {
            val conn = RelayConn("http://127.0.0.1:${a.address.port}/k/x", okhttp3.Dns.SYSTEM).apply { connectTimeout = 2000; readTimeout = 2000 }
            assertEquals("the redirect is an answer, not a road", 302, conn.responseCode)
            assertEquals("and nothing was sent to where it pointed", 0, hitB.get())
            conn.disconnect()
        } finally { a.stop(0); b.stop(0) }
    }

    @Test fun aRelayConnectionPutsTheExactBodyAndReadsTheAnswer() {
        var got: ByteArray? = null
        var method: String? = null
        val s = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        s.createContext("/") { ex -> got = ex.requestBody.readBytes(); method = ex.requestMethod; ex.sendResponseHeaders(204, -1); ex.close() }
        s.start()
        try {
            val payload = ByteArray(5000) { (it % 251).toByte() }
            val conn = RelayConn("http://127.0.0.1:${s.address.port}/k/x", okhttp3.Dns.SYSTEM).apply {
                requestMethod = "PUT"; doOutput = true; connectTimeout = 2000; readTimeout = 2000
                setRequestProperty("Content-Type", "application/octet-stream"); setBody(payload)
            }
            assertEquals(204, conn.responseCode)
            assertEquals("PUT", method)
            assertTrue(payload.contentEquals(got))
            conn.disconnect()
        } finally { s.stop(0) }
    }

    @Test fun everyRelayRequestSharesOnePoolAndKeepsThePinnedPolicy() {
        val dns = RelayPinnedDns(ownerTrusted = { false }, resolve = { listOf(ip("93.184.216.34")) })
        val a = RelayHttp.client(dns, 1500, 2500)
        val b = RelayHttp.client(dns, 3000, 4000)
        assertTrue("one connection pool for every request", a.connectionPool === b.connectionPool)
        assertTrue("one dispatcher too", a.dispatcher === b.dispatcher)
        assertEquals(1500, a.connectTimeoutMillis); assertEquals(2500, a.readTimeoutMillis)
        assertEquals(3000, b.connectTimeoutMillis); assertEquals(4000, b.readTimeoutMillis)
        for (c in listOf(a, b)) {
            assertTrue("the pinned resolver, not the system one", c.dns === dns)
            assertEquals("no proxy", java.net.Proxy.NO_PROXY, c.proxy)
            assertTrue("no redirects", !c.followRedirects && !c.followSslRedirects)
        }
    }

    @Test fun requestsToOneRelayReuseOneConnection() {
        val ports = java.util.Collections.synchronizedSet(HashSet<Int>())
        val s = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        s.createContext("/") { ex -> ports.add(ex.remoteAddress.port); val b = "ok".toByteArray(); ex.sendResponseHeaders(200, b.size.toLong()); ex.responseBody.use { it.write(b) } }
        s.start()
        try {
            repeat(5) {
                val conn = RelayConn("http://127.0.0.1:${s.address.port}/k/$it", okhttp3.Dns.SYSTEM).apply { connectTimeout = 2000; readTimeout = 2000 }
                assertEquals(200, conn.responseCode)
                assertEquals("ok", conn.inputStream.readBytes().decodeToString())
                conn.disconnect()
            }
            assertEquals("five requests, one connection (no handshake each time)", 1, ports.size)
        } finally { s.stop(0) }
    }

    @Test fun aSharedClientStillRefusesAPrivateAnswerForAnAnnouncedName() {
        // The same shared client, but the resolver is the vetted one: a request by NAME to a refused address fails.
        val dns = RelayPinnedDns(ownerTrusted = { false }, resolve = { listOf(ip("127.0.0.1")) })
        val conn = RelayConn("http://relay.example.org:9/k/x", dns).apply { connectTimeout = 1000; readTimeout = 1000 }
        try { conn.responseCode; fail("the name resolves to loopback") } catch (_: java.io.IOException) {}
    }

    @Test fun aNameRefusedOnlyForAPrivateAnswerIsReportedSoTheOwnerCanBeAskedOnce() {
        val seen = ArrayList<String>()
        val lan = RelayPinnedDns(ownerTrusted = { false }, onPrivateRefusal = { seen.add(it) }, resolve = { listOf(ip("93.184.216.34"), ip("192.168.1.5")) })
        try { lan.lookup("Nas.Example.org"); fail() } catch (_: UnknownHostException) {}
        assertEquals(listOf("nas.example.org"), seen)
        // Loopback or metadata is not the home-network signal, and a name the owner added is not refused at all.
        val loop = RelayPinnedDns(ownerTrusted = { false }, onPrivateRefusal = { seen.add(it) }, resolve = { listOf(ip("127.0.0.1")) })
        try { loop.lookup("evil.example.org"); fail() } catch (_: UnknownHostException) {}
        val owner = RelayPinnedDns(ownerTrusted = { true }, onPrivateRefusal = { seen.add(it) }, resolve = { listOf(ip("192.168.1.5")) })
        assertEquals(listOf(ip("192.168.1.5")), owner.lookup("nas.example.org"))
        assertEquals(listOf("nas.example.org"), seen)
    }
}

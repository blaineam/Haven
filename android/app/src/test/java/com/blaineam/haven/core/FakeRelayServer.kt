package com.blaineam.haven.core

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.net.URLDecoder
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * An in-process stand-in for `haven-relay`'s signed-HTTP lane: GET / HEAD / PUT on `/k/<key>` and the
 * delta LIST on `/l/<prefix>`, backed by a plain map. Every request is recorded in [hits]. It never
 * checks the signature (the tests swap `HavenNet.httpAuthSigner` for a stub), it only holds bytes.
 */
class FakeRelayServer {
    class Hit(val method: String, val path: String, val body: ByteArray, val range: String? = null)

    val store = ConcurrentHashMap<String, ByteArray>()
    val hits = CopyOnWriteArrayList<Hit>()
    /** Every request answers with this status while set (a refusing or broken relay). */
    @Volatile var forceStatus: Int? = null
    /** Keys whose GET answers this status instead of the stored bytes. */
    val getStatus = ConcurrentHashMap<String, Int>()
    /** Keys whose PUT is answered with this status (and not stored). */
    val putStatus = ConcurrentHashMap<String, Int>()
    /** Keys whose PUT is received but not stored or answered until the latch opens (a slow upload). */
    val putGate = ConcurrentHashMap<String, CountDownLatch>()
    /** Keys whose GET is received and never answered until the latch opens (a file the relay hangs on). */
    val getGate = ConcurrentHashMap<String, CountDownLatch>()
    /** Keys whose NEXT GET answers this status; the one after that is served. */
    val getStatusOnce = ConcurrentHashMap<String, Int>()
    /** A slow connection: every request takes [latencyMs], and all of them share [bytesPerSecond]. Answers are
     *  scheduled for when their last byte would arrive; nothing sleeps. */
    class Link(private val latencyMs: Long, private val bytesPerSecond: Long) {
        private val clock = java.util.concurrent.Executors.newScheduledThreadPool(4) { r -> Thread(r).apply { isDaemon = true } }
        private var freeAt = 0L
        fun carry(bytes: Int, then: () -> Unit) { clock.schedule({ slice(bytes, then) }, latencyMs, TimeUnit.MILLISECONDS) }
        /** In slices, so a small file does not wait for the whole of a big one. */
        private fun slice(left: Int, then: () -> Unit) {
            if (left <= 0) { runCatching(then); return }
            val now = System.currentTimeMillis()
            val n = minOf(left, 16 * 1024)
            val wait = synchronized(this) { freeAt = maxOf(freeAt, now) + n * 1000L / bytesPerSecond; freeAt - now }
            clock.schedule({ slice(left - n, then) }, wait, TimeUnit.MILLISECONDS)
        }
    }
    @Volatile var link: Link? = null
    /** Serve `Range: bytes=-N` as haven-relay does (206 when N is shorter than the body). False =
     *  a relay older than ranges, which sends the whole body. */
    @Volatile var honorsRange = true
    private val puts = CopyOnWriteArrayList<CountDownLatch>()
    private val getWaiters = CopyOnWriteArrayList<Pair<String, CountDownLatch>>()
    private lateinit var server: HttpServer
    lateinit var base: String
        private set

    fun start(): FakeRelayServer {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { ex -> handle(ex) }
        // One request at a time, as the default does, except while a request is held open or the link is slow: the rest must get through.
        server.setExecutor { r -> if (putGate.isEmpty() && getGate.isEmpty() && link == null) r.run() else thread(isDaemon = true) { r.run() } }
        server.start()
        base = "http://127.0.0.1:${server.address.port}"
        return this
    }

    fun stop() { server.stop(0) }

    /** A latch that opens after [n] more PUTs land (the only way to wait on a fire-and-forget upload without sleeping). */
    fun latchForPuts(n: Int): CountDownLatch = CountDownLatch(n).also { puts += it }

    /** A latch that opens when a GET of a key containing [part] arrives. */
    fun latchForGet(part: String): CountDownLatch = CountDownLatch(1).also { getWaiters += part to it }

    fun awaitPuts(latch: CountDownLatch): Boolean = latch.await(10, TimeUnit.SECONDS)

    fun puts() = hits.filter { it.method == "PUT" }

    private fun handle(ex: HttpExchange) {
        val body = ex.requestBody.readBytes()
        val path = ex.requestURI.rawPath
        val range = ex.requestHeaders.getFirst("Range")
        hits += Hit(ex.requestMethod, path, body, range)
        val key = if (path.startsWith("/k/")) URLDecoder.decode(path.removePrefix("/k/"), "UTF-8") else null
        if (ex.requestMethod == "GET" && key != null) getGate[key]?.await(60, TimeUnit.SECONDS)
        val once = if (ex.requestMethod == "GET" && key != null) getStatusOnce.remove(key) else null
        var status = forceStatus ?: 200
        var out = ByteArray(0)
        if (forceStatus == null) when {
            path.startsWith("/l/") -> {
                val prefix = URLDecoder.decode(path.removePrefix("/l/"), "UTF-8")
                val keys = store.keys.filter { it.startsWith(prefix) }.sorted()
                val digest = keys.joinToString(",").hashCode().toString()
                ex.responseHeaders.add("X-Haven-List-Digest", digest)
                if (ex.requestHeaders.getFirst("X-Haven-List-Digest") == digest) status = 204
                else out = (keys.joinToString("\n") + "\n\n").toByteArray()
            }
            ex.requestMethod == "HEAD" -> status = if (store.containsKey(key)) 200 else 404
            ex.requestMethod == "GET" -> {
                val forced = getStatus[key]
                val v = store[key]
                if (once != null) status = once else if (forced != null) status = forced else if (v == null) status = 404 else out = v
                val suffix = range?.removePrefix("bytes=-")?.toIntOrNull()
                if (status == 200 && honorsRange && suffix != null && suffix < out.size) {
                    status = 206
                    out = out.copyOfRange(out.size - suffix, out.size)
                }
            }
            ex.requestMethod == "PUT" -> { putGate[key]?.await(10, TimeUnit.SECONDS); val forced = putStatus[key]; if (forced != null) status = forced else store[key!!] = body }
        }
        val answer: () -> Unit = {
            if (ex.requestMethod == "HEAD") ex.sendResponseHeaders(status, -1)
            else if (status == 204) ex.sendResponseHeaders(204, -1)
            else { ex.sendResponseHeaders(status, if (out.isEmpty()) -1 else out.size.toLong()); if (out.isNotEmpty()) ex.responseBody.use { it.write(out) } }
            ex.close()
            if (ex.requestMethod == "PUT") puts.forEach { it.countDown() }
            if (ex.requestMethod == "GET" && key != null) getWaiters.forEach { (part, l) -> if (key.contains(part)) l.countDown() }
        }
        link?.carry(maxOf(out.size, body.size), answer) ?: answer()
    }
}

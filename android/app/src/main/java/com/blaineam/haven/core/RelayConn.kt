package com.blaineam.haven.core

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.RequestBody.Companion.toRequestBody

/**
 * A relay's resolver for the connection itself: it resolves the name, refuses the connection unless
 * EVERY answer is one a relay may use ([RelayUrls.refusedAnswer]: loopback, link-local, metadata,
 * multicast and reserved answers are never acceptable; a private or CGNAT answer only for a relay the
 * owner added), and hands back exactly the addresses it checked. OkHttp dials those and does not
 * resolve again, so a name whose records change between the check and the connect (a zone with a
 * zero TTL) cannot send the connection somewhere the check did not see. A reused connection was
 * made to an address checked when it was opened. IP literals are never resolved (OkHttp bypasses the
 * resolver for them) and are judged by the URL rules.
 */
internal class RelayPinnedDns(
    private val ownerTrusted: (String) -> Boolean,
    /** Told when a name is refused only because it resolved to a private or tailnet address. */
    private val onPrivateRefusal: (String) -> Unit = {},
    private val resolve: (String) -> List<InetAddress> = { h -> InetAddress.getAllByName(h).toList() },
) : okhttp3.Dns {
    override fun lookup(hostname: String): List<InetAddress> {
        val host = hostname.lowercase().trim('[', ']')
        val answers = resolve(host)
        if (answers.isEmpty()) throw UnknownHostException(hostname)
        val trusted = ownerTrusted(host)
        val texts = answers.map { it.hostAddress.orEmpty().substringBefore('%') }
        val refused = RelayUrls.refusedAnswer(host, trusted) { texts }
        if (!trusted && RelayUrls.refusedForPrivateAnswer(host, texts)) onPrivateRefusal(host)
        if (refused != null) throw UnknownHostException("relay name resolves to an address a relay may not use")
        return answers
    }
}

/**
 * The one OkHttp client every relay request is made from. Its connection pool is shared, so a sync
 * that sends many requests to one relay reuses TLS connections (as `HttpURLConnection` keep-alive
 * did) instead of paying a handshake each time. The policy that makes a relay request safe is fixed
 * HERE and cannot be left out by a caller: no proxy (the name is resolved by the vetted resolver, never
 * by a proxy), no redirects, and only the pinned [okhttp3.Dns] it is given. A pooled connection was
 * made to addresses that resolver checked when it was opened; the resolver is looked at again for every
 * new connection. Pass the SAME [okhttp3.Dns] instance each time: OkHttp keys pooled connections by it.
 */
internal object RelayHttp {
    private val base: okhttp3.OkHttpClient by lazy {
        okhttp3.OkHttpClient.Builder()
            .connectionPool(okhttp3.ConnectionPool(8, 60, TimeUnit.SECONDS))
            .proxy(java.net.Proxy.NO_PROXY)
            .followRedirects(false).followSslRedirects(false)
            .build()
    }

    /** A client with this resolver and these timeouts; it shares the pool (and dispatcher) of [base]. */
    fun client(dns: okhttp3.Dns, connectTimeoutMs: Int, readTimeoutMs: Int): okhttp3.OkHttpClient =
        base.newBuilder()
            .dns(dns)
            .connectTimeout(connectTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
            .readTimeout(readTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
            .build()
}

/**
 * The slice of `HttpURLConnection` the relay paths use, backed by OkHttp so the connection goes to the
 * addresses [RelayPinnedDns] vetted instead of a second, unchecked lookup. The request runs on the
 * first call that needs an answer (`responseCode`, a header, the body), like `HttpURLConnection`.
 * Redirects are not followed: a relay answers where it is asked, and a 3xx is a failure (the old
 * connection followed them to wherever they led, with the signed request in hand).
 */
internal class RelayConn(private val url: String, private val dns: okhttp3.Dns) {
    var requestMethod: String = "GET"
    var doOutput: Boolean = false
    var connectTimeout: Int = 0
    var readTimeout: Int = 0
    private val headers = LinkedHashMap<String, String>()
    private var body: ByteArray? = null
    private var out: ByteArrayOutputStream? = null
    private var response: okhttp3.Response? = null
    @Volatile private var call: okhttp3.Call? = null
    @Volatile private var abandoned = false

    fun setRequestProperty(name: String, value: String) { headers[name] = value }
    /** The request body, for a method that sends one (PUT). */
    fun setBody(bytes: ByteArray) { body = bytes }
    fun setFixedLengthStreamingMode(length: Int) {}   // OkHttp sends the known length by itself
    val outputStream: java.io.OutputStream get() = ByteArrayOutputStream().also { out = it }

    private fun execute(): okhttp3.Response {
        response?.let { return it }
        val payload = body ?: out?.toByteArray()
        val client = RelayHttp.client(dns, connectTimeout, readTimeout)
        val rb = okhttp3.Request.Builder().url(url)
        headers.forEach { (k, v) -> rb.header(k, v) }
        val reqBody = when {
            requestMethod == "GET" || requestMethod == "HEAD" -> null
            else -> (payload ?: ByteArray(0)).toRequestBody(headers["Content-Type"]?.toMediaTypeOrNull())
        }
        val req = rb.method(requestMethod, reqBody).build()
        val c = client.newCall(req).also { call = it }
        if (abandoned) c.cancel()
        return try { c.execute().also { response = it } } catch (e: IOException) { throw e } catch (e: RuntimeException) { throw IOException(e) }
    }

    val responseCode: Int get() = execute().code
    fun getHeaderField(name: String): String? = execute().header(name)
    val inputStream: InputStream get() = execute().body.byteStream()
    /** Stop waiting for it, from another thread. */
    fun abandon() { abandoned = true; call?.cancel() }
    fun disconnect() { runCatching { response?.close() }; runCatching { call?.cancel() } }
}

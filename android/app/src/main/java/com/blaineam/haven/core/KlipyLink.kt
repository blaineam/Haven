package com.blaineam.haven.core

import org.json.JSONObject
import java.net.URLEncoder

/**
 * Klipy GIFs: every rule about WHAT a Klipy link is, in one pure object (no Android, no state, no network).
 *
 * The sender controls the text of a message, so this is the safety gate: a received message becomes a
 * Klipy card only when its text is exactly one link that passes [parse]; nothing else is ever fetched.
 * The constants are the contract in docs/klipy-gifs.json (KlipyLinkTest compares them) and mirror the
 * iOS / desktop clients. See docs/KLIPY-GIFS.md.
 */
object KlipyLink {
    val MEDIA_HOSTS: List<String> = listOf("static.klipy.com", "static1.klipy.com", "static2.klipy.com")
    val MEDIA_EXTENSIONS: List<String> = listOf("gif", "webp")
    const val MAX_URL_LENGTH = 512
    const val MIN_DIMENSION = 1
    const val MAX_DIMENSION = 4000

    const val API_HOST = "api.klipy.com"
    const val SEARCH_PATH = "/api/v1/{app_key}/gifs/search"
    const val TRENDING_PATH = "/api/v1/{app_key}/gifs/trending"
    const val PER_PAGE = 24
    const val CONTENT_FILTER = "medium"
    const val FORMAT_FILTER = "gif,webp"
    const val SEND_CUSTOMER_ID = false
    const val SEND_LOCALE = false
    const val SHARE_TRIGGER = false
    const val CACHE_MEDIA = false

    /** Klipy's attribution rules: the search field's placeholder and the line under the results. */
    const val SEARCH_PLACEHOLDER = "Search KLIPY"
    const val POWERED_BY = "Powered by KLIPY"

    /** Debounce between the last keystroke and a search request (testing keys allow 100 requests an hour). */
    const val SEARCH_DEBOUNCE_MS = 400L

    /** A valid card: [url] is what is fetched (no fragment), [width]/[height] size the placeholder. */
    data class Link(val url: String, val width: Int?, val height: Int?) {
        /** Width over height for the placeholder, clamped so a hostile fragment cannot make a sliver. */
        val aspect: Float
            get() = if (width != null && height != null) (width.toFloat() / height).coerceIn(0.4f, 2.5f) else 16f / 9f
    }

    private val SCHEME = "https://"

    private fun pathChar(c: Char) = c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c == '/' || c == '_' || c == '.' || c == '-'

    private fun dimension(s: String): Int? {
        if (s.isEmpty() || s.length > 4 || !s.all { it in '0'..'9' }) return null
        return s.toInt().takeIf { it in MIN_DIMENSION..MAX_DIMENSION }
    }

    /**
     * [text] as a Klipy card, or null when it is anything else. The whole text (surrounding whitespace aside)
     * must be one `https://<allowed host>/<path>.<gif|webp>[#w=<int>&h=<int>]` of at most [MAX_URL_LENGTH] chars.
     * Matching is exact and case-sensitive: no userinfo, port, query, uppercase host, extra text or lookalike.
     */
    fun parse(text: String): Link? {
        val s = text.trim { it <= ' ' }
        if (s.isEmpty() || s.length > MAX_URL_LENGTH || !s.startsWith(SCHEME)) return null
        val rest = s.substring(SCHEME.length)
        val hash = rest.indexOf('#')
        val base = if (hash >= 0) rest.substring(0, hash) else rest
        val fragment = if (hash >= 0) rest.substring(hash + 1) else null
        val slash = base.indexOf('/')
        if (slash <= 0) return null
        val host = base.substring(0, slash)
        if (host !in MEDIA_HOSTS) return null
        val path = base.substring(slash)
        if (path.length < 2 || !path.all { pathChar(it) }) return null
        val dot = path.lastIndexOf('.')
        if (dot < 0 || dot == path.length - 1) return null
        val ext = path.substring(dot + 1)
        if (ext !in MEDIA_EXTENSIONS || path[dot - 1] == '/') return null
        var w: Int? = null
        var h: Int? = null
        if (fragment != null) {
            val m = Regex("""w=([0-9]+)&h=([0-9]+)""").matchEntire(fragment) ?: return null
            w = dimension(m.groupValues[1]) ?: return null
            h = dimension(m.groupValues[2]) ?: return null
        }
        return Link(SCHEME + base, w, h)
    }

    /** True for a bare media URL that may be fetched (a card's url or a search result), never anything else. */
    fun isFetchable(url: String): Boolean = parse(url)?.let { it.url == url } == true

    // ── API shape ──

    /** Search (non-blank [query]) or trending (blank) request URL. Sends no customer id, locale or share trigger. */
    fun apiUrl(appKey: String, query: String, page: Int): String {
        val q = query.trim()
        val path = (if (q.isEmpty()) TRENDING_PATH else SEARCH_PATH).replace("{app_key}", appKey)
        val params = buildString {
            if (q.isNotEmpty()) append("q=").append(URLEncoder.encode(q, "UTF-8")).append('&')
            append("page=").append(page.coerceAtLeast(1)).append("&per_page=").append(PER_PAGE)
            append("&content_filter=").append(CONTENT_FILTER).append("&format_filter=").append(FORMAT_FILTER)
        }
        return "https://$API_HOST$path?$params"
    }

    /** One search result: [sources] are the files to attach from, best first (never empty), [previewUrl] a small still-capable image. */
    data class Item(val id: String, val sources: List<String>, val previewUrl: String, val width: Int?, val height: Int?)
    data class Page(val items: List<Item>, val hasNext: Boolean, val currentPage: Int)

    private val SEND_ORDER = listOf("md" to "gif", "md" to "webp", "sm" to "gif", "sm" to "webp")
    private val PREVIEW_ORDER = listOf("sm" to "gif", "xs" to "gif", "sm" to "webp", "xs" to "webp", "md" to "gif", "md" to "webp")

    /**
     * The picked GIF as an attachment: the first of [sources] that loads and that [stage] accepts, best size first,
     * each asked for once. A refusal is told to the person; the GIF is never sent as a link instead.
     */
    fun attach(sources: List<String>, load: (String) -> ByteArray?, stage: (ByteArray) -> Ingest): Ingest {
        var why = Reject.FAILED
        for (url in sources) {
            when (val r = stage(load(url) ?: continue)) {
                is Ingest.Ok -> return r
                is Ingest.Refused -> if (r.why == Reject.TOO_BIG || r.why == Reject.TOO_LARGE_DIMENSIONS) why = Reject.TOO_BIG
            }
        }
        return Ingest.Refused(why)
    }

    private fun pick(file: JSONObject, order: List<Pair<String, String>>): Triple<String, Int?, Int?>? {
        for ((size, fmt) in order) {
            val node = file.optJSONObject(size)?.optJSONObject(fmt) ?: continue
            val url = node.optString("url", "")
            if (!isFetchable(url)) continue
            return Triple(url, node.optInt("width", 0).takeIf { it > 0 }, node.optInt("height", 0).takeIf { it > 0 })
        }
        return null
    }

    /**
     * The documented response `{"result":true,"data":{"data":[ITEM],"current_page":1,"per_page":24,"has_next":true}}`.
     * Items whose urls fail the allowlist are dropped. `id` may exceed 2^53, so it is only ever read as text.
     * Returns null for anything that is not that shape.
     */
    fun parsePage(json: String): Page? = try {
        val root = JSONObject(json)
        if (root.optBoolean("result", false).not()) null else {
            val data = root.optJSONObject("data")
            val arr = data?.optJSONArray("data")
            if (data == null || arr == null) null else {
                val items = ArrayList<Item>()
                for (i in 0 until arr.length()) {
                    val file = arr.optJSONObject(i)?.optJSONObject("file") ?: continue
                    val sources = SEND_ORDER.mapNotNull { pick(file, listOf(it)) }
                    val best = sources.firstOrNull() ?: continue
                    val preview = pick(file, PREVIEW_ORDER)?.first ?: best.first
                    items += Item(arr.getJSONObject(i).optString("id", best.first), sources.map { it.first }, preview, best.second, best.third)
                }
                Page(items, data.optBoolean("has_next", false), data.optInt("current_page", 1))
            }
        }
    } catch (_: Exception) { null }
}

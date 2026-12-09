package com.blaineam.haven.core

/**
 * JVM unit tests have no native library, so [RelayUrls.announcePolicy] (which calls core's shared
 * predicate through the FFI) is swapped for this stand-in. It only mirrors the contract the Kotlin
 * plumbing relies on (https, host not loopback / private / link-local); the real address rules are
 * pinned by the table tests in core (`haven-p2p` relayurl, `haven_ffi` relay_url), not re-implemented here.
 */
object TestAnnouncePolicy : RelayUrls.AnnouncePolicy {
    private fun host(u: String) = runCatching { java.net.URI(u).host }.getOrNull()?.lowercase()?.trim('[', ']')
    private fun bad(h: String) = h == "localhost" || h.endsWith(".localhost") || h.contains(":") ||
        Regex("""^(127|10|0|169\.254|192\.168|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\..*""").matches(h) || !h.contains(".")
    override fun urlOk(url: String, alreadyHeld: List<String>): Boolean {
        if (!url.startsWith("https://")) return false
        val h = host(url) ?: return false
        return !bad(h) || (alreadyHeld.contains(url) && h.startsWith("192.168."))
    }
    override fun derpOk(url: String) = urlOk(url, emptyList())
    override fun turnOk(url: String) = url.startsWith("turn:") || url.startsWith("turns:")
    fun install() { RelayUrls.announcePolicy = this }
}

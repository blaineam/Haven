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
    /** Stand-in for core's interface rule: an owner-added relay may use private hosts, nobody gets loopback or metadata. */
    override fun interfaceUrlOk(url: String, ownerAdded: Boolean): Boolean {
        val h = host(url) ?: return false
        if (h == "localhost" || h.endsWith(".localhost") || h.startsWith("127.") || h.startsWith("169.254.") || h == "::1" || h.startsWith("0.")) return false
        if (!(url.startsWith("https://") || (ownerAdded && url.startsWith("http://")))) return false
        return ownerAdded || !bad(h)
    }
    override fun interfaceDerpOk(url: String, ownerAdded: Boolean) = interfaceUrlOk(url, ownerAdded)
    override fun interfaceTurnOk(url: String, ownerAdded: Boolean): Boolean {
        if (!(url.startsWith("turn:") || url.startsWith("turns:"))) return false
        val h = url.substringAfter(":").substringBefore("?").substringBefore(":").lowercase()
        if (h == "localhost" || h.startsWith("127.") || h.startsWith("169.254.")) return false
        return ownerAdded || !bad(h)
    }
    private fun tailnetName(u: String) = host(u)?.trimEnd('.')?.endsWith(".ts.net") == true
    override fun legacyKeepsOwnerTrust(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>): Boolean =
        httpUrls.any { !urlOk(it, emptyList()) || tailnetName(it) } ||
            (derpUrl.isNotBlank() && (!derpOk(derpUrl) || tailnetName(derpUrl))) || turnUrls.any { !turnOk(it) }
    override fun legacyNeedsDecision(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>): Boolean {
        if (legacyKeepsOwnerTrust(httpUrls, derpUrl, turnUrls)) return false
        return (httpUrls + derpUrl).mapNotNull { host(it) }.any { h -> !h.contains(":") && !h.all { it.isDigit() || it == '.' } }
    }
    override fun dnsAnswerNeedsOwner(name: String, ip: String): Boolean =
        Regex("""^(10|192\.168|172\.(1[6-9]|2\d|3[01])|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\..*""").matches(ip) || ip.startsWith("fd") || ip.startsWith("fc")
    override fun dnsAnswerOk(name: String, ip: String, ownerTrusted: Boolean): Boolean {
        if (ip.startsWith("127.") || ip == "::1") return ownerTrusted || name == "localhost"
        if (ip.startsWith("169.254.") || ip.startsWith("0.") || ip.startsWith("fe80")) return false
        if (Regex("""^(10|192\.168|172\.(1[6-9]|2\d|3[01])|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\..*""").matches(ip) || ip.startsWith("fd") || ip.startsWith("fc")) return ownerTrusted
        return true
    }
    fun install() { RelayUrls.announcePolicy = this }
}

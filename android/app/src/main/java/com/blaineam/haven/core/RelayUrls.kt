package com.blaineam.haven.core

/**
 * Which of a relay's announced HTTP URLs are worth trying from where WE are.
 *
 * A relay hosted inside the app announces every LAN IPv4 it has, which is right for a member on the
 * same network and useless to everyone else — a `192.168.4.x` URL cannot be reached from a
 * `10.0.0.x` network, ever. Those URLs are tried FIRST (HTTP is the preferred media path), so every
 * remote member burned a connect attempt and a timeout per operation on an address that could never
 * work, then fell through to iroh in a worse state.
 *
 * Kept here as a PURE function — no network, no Android context — so the rule that decides whether a
 * media path is even attempted can be tested directly. iOS `RelayMailboxStore.urlPlausiblyReachable`.
 */
object RelayUrls {

    /** The `a.b.c` /24 prefixes of our own interfaces, from a list of dotted-quad IPv4 strings. */
    fun prefixes(ourIPv4s: List<String>): Set<String> =
        ourIPv4s.mapNotNullTo(HashSet()) { ip ->
            ip.split(".").takeIf { it.size == 4 }?.take(3)?.joinToString(".")
        }

    /**
     * Public hosts and hostnames are always worth a try; a PRIVATE address only when one of our own
     * interfaces sits on the same /24. A URL we cannot parse is not tried at all.
     */
    fun plausiblyReachable(url: String, ourPrefixes: Set<String>): Boolean {
        val host = runCatching { java.net.URI(url).host }.getOrNull() ?: return false
        val labels = host.split(".")
        val parts = labels.mapNotNull { it.toIntOrNull() }
        // A dotted quad, or something else entirely (a hostname/domain — assume routable).
        if (labels.size != 4 || parts.size != 4 || parts.any { it !in 0..255 }) return true
        val isPrivate = parts[0] == 10 ||
            (parts[0] == 172 && parts[1] in 16..31) ||
            (parts[0] == 192 && parts[1] == 168)
        if (!isPrivate) return true
        return ourPrefixes.contains(parts.take(3).joinToString("."))
    }

    /**
     * Which announced URLs may skip their failure cool-down: only NEW ones — a URL we did not hold,
     * or every URL when the token changed (a restarted / re-keyed relay). A plain re-announce of the
     * interface we already hold is not evidence the door works (members keep announcing a relay for
     * 5 min after it dies). `heldUrls == null` = a relay we never held. iOS `urlsToForgive` parity.
     */
    fun urlsToForgive(heldUrls: List<String>?, heldToken: String?, announced: List<String>, token: String): List<String> {
        if (heldUrls == null || heldUrls.isEmpty() || heldToken != token) return announced
        val old = heldUrls.toSet()
        return announced.filter { it !in old }
    }

    /** How long an interface we moved AWAY from stays a known-stale echo. Outlasts the 5-minute
     *  re-announce tail members keep up for a relay, plus mailbox replays of older frame-19s. */
    const val REVERT_GUARD_MS = 10 * 60_000L

    /** The interface (urls + token) we replaced, and when. */
    data class Replaced(val urls: List<String>, val token: String, val atMs: Long)

    /**
     * Is a frame-19 announce of [announced]/[token] just a STALE ECHO of the interface we moved off?
     *
     * Announces carry no generation, and every member re-announces whatever URLs it holds — and the
     * mailbox re-delivers older frame-19 copies — so for a while after a relay moves its door the
     * old and new interfaces arrive interleaved. Adopting whichever spoke last flip-flopped a member
     * between them (gate-8: Android "learned" R_A's interface 7 times in 8 s and kept hitting the
     * abandoned port). Only an exact revert to the set we replaced, inside [REVERT_GUARD_MS], is
     * refused; the relay's own self-published interface doc (fetched over iroh when the current
     * door fails) is authoritative and bypasses this, so a relay that really did move back heals.
     */
    fun isStaleRevert(replaced: Replaced?, announced: List<String>, token: String, nowMs: Long): Boolean {
        if (replaced == null) return false
        if (nowMs < replaced.atMs || nowMs - replaced.atMs >= REVERT_GUARD_MS) return false
        return replaced.token == token && replaced.urls.toSet() == announced.toSet()
    }

    // ---- https everywhere ----------------------------------------------------------------------

    private fun hostOf(url: String): String? =
        runCatching { java.net.URI(url).host }.getOrNull()?.lowercase()?.trim('[', ']')?.takeIf { it.isNotEmpty() }

    private fun v4(host: String): List<Int>? =
        host.split(".").mapNotNull { it.toIntOrNull() }.takeIf { it.size == 4 && host.split(".").size == 4 && it.all { n -> n in 0..255 } }

    /** Loopback, link-local or unspecified: never a relay another member may point us at. */
    fun isLoopbackOrLinkLocal(host: String): Boolean {
        val h = host.lowercase().trim('[', ']')
        if (h == "localhost" || h.endsWith(".localhost") || h == "::1" || h == "::" || h == "0:0:0:0:0:0:0:1") return true
        if (h.startsWith("fe8") || h.startsWith("fe9") || h.startsWith("fea") || h.startsWith("feb")) return true   // fe80::/10
        if (h.startsWith("::ffff:")) return isLoopbackOrLinkLocal(h.removePrefix("::ffff:"))
        val q = v4(h) ?: return false
        return q[0] == 127 || q[0] == 0 || (q[0] == 169 && q[1] == 254)
    }

    /** A private-network address (RFC 1918, unique-local IPv6, or a `.local` name). */
    fun isPrivateHost(host: String): Boolean {
        val h = host.lowercase().trim('[', ']')
        if (h.endsWith(".local")) return true
        if (h.startsWith("fc") || h.startsWith("fd")) return h.contains(":")
        val q = v4(h) ?: return false
        return q[0] == 10 || (q[0] == 172 && q[1] in 16..31) || (q[0] == 192 && q[1] == 168)
    }

    /**
     * The one judge of an address a circle ANNOUNCEMENT may teach: core's `haven_p2p::relayurl`, called
     * through the FFI so Android, Apple, desktop and web cannot disagree (IPv4 in every numeric form,
     * mapped / transition IPv6, private, CGNAT, link-local, `.local` / `.internal`, userinfo tricks,
     * port policy). Remote data only: a relay the owner typed in or scanned is not judged here, and a
     * private or CGNAT https literal survives only when this device already holds that exact URL for
     * that relay. A test swaps [announcePolicy] because the JVM unit tests have no native library.
     */
    interface AnnouncePolicy {
        fun urlOk(url: String, alreadyHeld: List<String>): Boolean
        fun derpOk(url: String): Boolean
        fun turnOk(url: String): Boolean
        /** A relay's own interface document: [ownerAdded] relays may name LAN / tailnet / `.local`
         *  addresses, every other relay is held to the public-https rule; never loopback or metadata. */
        fun interfaceUrlOk(url: String, ownerAdded: Boolean): Boolean
        fun interfaceDerpOk(url: String, ownerAdded: Boolean): Boolean
        fun interfaceTurnOk(url: String, ownerAdded: Boolean): Boolean
        /** One-time upgrade rule for a relay saved before entries recorded who added them: keep owner
         *  trust only when a stored address fails the public-https rule or is a Tailscale name (an
         *  announcement could not have taught it). */
        fun legacyKeepsOwnerTrust(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>): Boolean
        /** For an entry that lost owner trust in that upgrade: is its provenance really unknown (a
         *  public-looking DNS name)? It is then marked unsure and the owner is asked once if a connection
         *  is later refused for a private answer. */
        fun legacyNeedsDecision(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>): Boolean
        /** Is [ip] refused for an ordinary name only because it is a private or tailnet address? */
        fun dnsAnswerNeedsOwner(name: String, ip: String): Boolean
        /** May a connection made for the NAME [name] go to the resolved address [ip]? */
        fun dnsAnswerOk(name: String, ip: String, ownerTrusted: Boolean): Boolean
    }

    private object FfiAnnouncePolicy : AnnouncePolicy {
        override fun urlOk(url: String, alreadyHeld: List<String>) = uniffi.haven_ffi.relayAnnounceUrlOk(url, alreadyHeld)
        override fun derpOk(url: String) = uniffi.haven_ffi.relayAnnounceDerpOk(url)
        override fun turnOk(url: String) = uniffi.haven_ffi.relayAnnounceTurnOk(url)
        override fun interfaceUrlOk(url: String, ownerAdded: Boolean) = uniffi.haven_ffi.relayInterfaceUrlOk(url, ownerAdded)
        override fun interfaceDerpOk(url: String, ownerAdded: Boolean) = uniffi.haven_ffi.relayInterfaceDerpOk(url, ownerAdded)
        override fun interfaceTurnOk(url: String, ownerAdded: Boolean) = uniffi.haven_ffi.relayInterfaceTurnOk(url, ownerAdded)
        override fun legacyKeepsOwnerTrust(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>) =
            uniffi.haven_ffi.relayLegacyEntryKeepsOwnerTrust(httpUrls, derpUrl, turnUrls)
        override fun legacyNeedsDecision(httpUrls: List<String>, derpUrl: String, turnUrls: List<String>) =
            uniffi.haven_ffi.relayLegacyEntryNeedsOwnerDecision(httpUrls, derpUrl, turnUrls)
        override fun dnsAnswerNeedsOwner(name: String, ip: String) = uniffi.haven_ffi.relayDnsAnswerNeedsOwner(name, ip)
        override fun dnsAnswerOk(name: String, ip: String, ownerTrusted: Boolean) = uniffi.haven_ffi.relayDnsAnswerOk(name, ip, ownerTrusted)
    }

    @Volatile var announcePolicy: AnnouncePolicy = FfiAnnouncePolicy

    /** A relay endpoint ANOTHER member announced: https on a public host ([alreadyHeld]: see [AnnouncePolicy]). */
    fun announcedOk(url: String, alreadyHeld: List<String> = emptyList()): Boolean = announcePolicy.urlOk(url, alreadyHeld)

    fun announcedDerpOk(url: String): Boolean = announcePolicy.derpOk(url)

    fun announcedTurnOk(url: String): Boolean = announcePolicy.turnOk(url)

    // ---- a relay's own interface document (remote data too) ------------------------------------

    /** The addresses a relay's self-published interface document may teach, each judged by core's
     *  shared predicate and by who added the relay ([ownerAdded]); see [AnnouncePolicy]. */
    fun interfaceUrls(urls: List<String>, ownerAdded: Boolean): List<String> =
        urls.map { it.trim() }.filter { announcePolicy.interfaceUrlOk(it, ownerAdded) }.distinct()

    fun interfaceDerp(url: String, ownerAdded: Boolean): String? =
        url.trim().trimEnd('/').takeIf { it.isNotEmpty() && announcePolicy.interfaceDerpOk(it, ownerAdded) }

    fun interfaceTurn(urls: List<String>, ownerAdded: Boolean): List<String> =
        urls.map { it.trim() }.filter { announcePolicy.interfaceTurnOk(it, ownerAdded) }.distinct()

    // ---- connect-time check of a DNS name -----------------------------------------------------

    /** True for a host that is an IP literal (those never reach a resolver, and are judged by the URL rules). */
    fun isIpLiteral(host: String): Boolean {
        val h = host.trim('[', ']')
        return h.contains(":") || (h.isNotEmpty() && h.all { it.isDigit() || it == '.' })
    }

    /**
     * The addresses [host] resolves to must all be ones a relay may use: loopback, link-local
     * (metadata), unspecified, multicast and reserved answers are refused for every name, private and
     * CGNAT answers unless the name belongs to a relay the owner added ([ownerTrusted]). Returns the
     * first refused address, or null when every answer is acceptable. Pure given [resolve].
     */
    fun refusedAnswer(host: String, ownerTrusted: Boolean, resolve: (String) -> List<String>): String? {
        if (isIpLiteral(host)) return null
        return resolve(host).firstOrNull { !announcePolicy.dnsAnswerOk(host, it, ownerTrusted) }
    }

    /** True when some answer for [host] is refused only because it is a private or tailnet address. */
    fun refusedForPrivateAnswer(host: String, answers: List<String>): Boolean =
        !isIpLiteral(host) && answers.any { announcePolicy.dnsAnswerNeedsOwner(host.lowercase(), it) }

    /** The owner's one question: an entry an upgrade could not place, that is not the owner's, whose name
     *  (any stored address) has since been refused for a private or tailnet answer. */
    fun awaitsOwnerDecision(e: HavenNet.RelayEntry, refusedHosts: Set<String>): Boolean {
        if (!e.ownerTrustUnsure || e.ownerAdded || !e.active) return false
        return (e.httpUrls + e.derpUrl + e.turnUrls).any { u ->
            val h = runCatching { java.net.URI(u).host }.getOrNull()?.lowercase() ?: return@any false
            h in refusedHosts
        }
    }

    fun announcedOnly(urls: List<String>, alreadyHeld: List<String> = emptyList()): List<String> =
        urls.filter { announcedOk(it, alreadyHeld) }.distinct()

    /** Plain http may carry relay traffic only to a private-network or loopback address. */
    fun cleartextAllowed(url: String): Boolean {
        val host = hostOf(url) ?: return false
        return isPrivateHost(host) || isLoopbackOrLinkLocal(host)
    }

    /** The https addresses to try for a stored public-host http URL: same authority, then the default port. */
    fun httpsCandidates(url: String): List<String> {
        if (!url.startsWith("http://")) return emptyList()
        val u = runCatching { java.net.URI(url) }.getOrNull() ?: return emptyList()
        val host = hostOf(url) ?: return emptyList()
        if (cleartextAllowed(url)) return emptyList()
        val path = (u.rawPath ?: "").trimEnd('/')
        val hostPart = if (host.contains(":")) "[$host]" else host
        val out = ArrayList<String>()
        if (u.port != -1) out.add("https://$hostPart:${u.port}$path")
        out.add("https://$hostPart$path")
        return out.distinct()
    }

    /**
     * Upgrade stored http URLs for public hosts to https when that host answers https ([answers] is
     * the probe), dropping the http form it replaces. An address that does not answer is kept as it
     * was (the relay is never lost); private and loopback addresses are left alone.
     */
    fun upgraded(urls: List<String>, answers: (String) -> Boolean): List<String> =
        urls.map { u -> httpsCandidates(u).firstOrNull(answers) ?: u }.distinct()
}

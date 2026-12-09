package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The field failure this encodes: an app-hosted relay on `192.168.4.x` announced that address to
 * members sitting on `10.0.0.x`. HTTP is the PREFERRED media path, so every remote member burned a
 * connect and a timeout per operation on an address that could never work before falling through to
 * iroh. Dropping it here is what makes the in-app relay behave like the CLI relay, which never had
 * the bug because it announces nothing unless told.
 */
class RelayUrlsTest {
    @org.junit.Before fun policy() = TestAnnouncePolicy.install()

    private val onTenDotZero = RelayUrls.prefixes(listOf("10.0.0.7"))

    @Test fun `a private address on a foreign subnet is never tried`() {
        assertFalse(RelayUrls.plausiblyReachable("http://192.168.4.21:8674", onTenDotZero))
        assertFalse(RelayUrls.plausiblyReachable("http://172.16.9.3:8674", onTenDotZero))
        assertFalse(RelayUrls.plausiblyReachable("http://10.9.9.9:8674", onTenDotZero))
    }

    @Test fun `a private address on our own 24 is the fast local path and is kept`() {
        assertTrue(RelayUrls.plausiblyReachable("http://10.0.0.5:8674", onTenDotZero))
        val onLan = RelayUrls.prefixes(listOf("192.168.4.99", "10.0.0.7"))
        assertTrue(RelayUrls.plausiblyReachable("http://192.168.4.21:8674", onLan))
        assertTrue(RelayUrls.plausiblyReachable("http://10.0.0.5:8674", onLan))
    }

    @Test fun `public addresses and hostnames are always worth a try`() {
        assertTrue(RelayUrls.plausiblyReachable("http://203.0.113.9:8674", onTenDotZero))
        assertTrue(RelayUrls.plausiblyReachable("https://relay.example.com", onTenDotZero))
        assertTrue(RelayUrls.plausiblyReachable("https://relay.example.com:8674/", onTenDotZero))
        // 172.x outside 16..31 is public space, not private.
        assertTrue(RelayUrls.plausiblyReachable("http://172.32.0.1:8674", onTenDotZero))
    }

    @Test fun `an unparseable url is not tried`() {
        assertFalse(RelayUrls.plausiblyReachable("not a url", onTenDotZero))
        assertFalse(RelayUrls.plausiblyReachable("", onTenDotZero))
    }

    @Test fun `prefixes ignores anything that is not a dotted quad`() {
        assertEquals(setOf("10.0.0"), RelayUrls.prefixes(listOf("10.0.0.7", "fe80::1", "garbage")))
    }

    @Test fun aReAnnounceOfADeadRelayKeepsItsCoolDown() {
        val held = listOf("http://127.0.0.1:8684", "http://10.0.0.4:18684")
        assertEquals(emptyList<String>(), RelayUrls.urlsToForgive(held, "t1", held, "t1"))
    }

    @Test fun aNewDoorOrARotatedTokenIsForgiven() {
        val held = listOf("http://127.0.0.1:8684")
        assertEquals(listOf("http://127.0.0.1:8686"), RelayUrls.urlsToForgive(held, "t1", listOf("http://127.0.0.1:8686"), "t1"))
        assertEquals(held, RelayUrls.urlsToForgive(held, "t1", held, "t2"))
        assertEquals(listOf("https://x.example"), RelayUrls.urlsToForgive(null, null, listOf("https://x.example"), "t"))
    }

    private val oldDoor = listOf("http://127.0.0.1:8684", "http://10.0.0.86:18684")
    private val newDoor = listOf("http://127.0.0.1:8686", "http://10.0.0.86:18686")

    @Test fun anEchoOfTheDoorWeMovedOffIsStale() {
        val r = RelayUrls.Replaced(oldDoor, "t", atMs = 1_000)
        assertTrue(RelayUrls.isStaleRevert(r, oldDoor, "t", nowMs = 2_000))
        assertTrue("order does not matter", RelayUrls.isStaleRevert(r, oldDoor.reversed(), "t", nowMs = 2_000))
    }

    @Test fun theNewDoorAndAnythingElseStillLand() {
        val r = RelayUrls.Replaced(oldDoor, "t", atMs = 1_000)
        assertFalse(RelayUrls.isStaleRevert(r, newDoor, "t", 2_000))
        assertFalse("a re-keyed old door is a real change", RelayUrls.isStaleRevert(r, oldDoor, "t2", 2_000))
        assertFalse("a third door", RelayUrls.isStaleRevert(r, listOf("http://127.0.0.1:8690"), "t", 2_000))
        assertFalse("nothing replaced yet", RelayUrls.isStaleRevert(null, oldDoor, "t", 2_000))
    }

    @Test fun theGuardExpires() {
        val r = RelayUrls.Replaced(oldDoor, "t", atMs = 0)
        assertTrue(RelayUrls.isStaleRevert(r, oldDoor, "t", RelayUrls.REVERT_GUARD_MS - 1))
        assertFalse(RelayUrls.isStaleRevert(r, oldDoor, "t", RelayUrls.REVERT_GUARD_MS))
        assertFalse("a backwards clock never pins it", RelayUrls.isStaleRevert(r, oldDoor, "t", -5))
    }

    @Test fun interleavedAnnouncesSettleOnTheNewDoor() {
        // The gate-8 shape: old and new arrive interleaved after R_A moves. Simulate handleRelayNode.
        var held = oldDoor
        var replaced: RelayUrls.Replaced? = null
        var flips = 0
        var t = 0L
        for (announced in listOf(newDoor, oldDoor, newDoor, oldDoor, oldDoor, newDoor, oldDoor)) {
            t += 1_000
            if (RelayUrls.isStaleRevert(replaced, announced, "t", t)) continue
            if (announced != held) { replaced = RelayUrls.Replaced(held, "t", t); held = announced; flips++ }
        }
        assertEquals(newDoor, held)
        assertEquals(1, flips)
    }

    @Test fun an_announced_endpoint_must_be_https_and_not_loopback_or_link_local() {
        assertTrue(RelayUrls.announcedOk("https://relay.example.org:8443"))
        // A private literal in an ANNOUNCEMENT is ignored unless this device already holds that URL.
        assertFalse(RelayUrls.announcedOk("https://192.168.1.5:8443"))
        assertTrue(RelayUrls.announcedOk("https://192.168.1.5:8443", listOf("https://192.168.1.5:8443")))
        assertFalse(RelayUrls.announcedOk("http://relay.example.org"))
        assertFalse(RelayUrls.announcedOk("http://192.168.1.5:8674"))
        assertFalse(RelayUrls.announcedOk("ftp://relay.example.org"))
        assertFalse(RelayUrls.announcedOk("https://127.0.0.1:8443"))
        assertFalse(RelayUrls.announcedOk("https://localhost/x"))
        assertFalse(RelayUrls.announcedOk("https://[::1]:8443"))
        assertFalse(RelayUrls.announcedOk("https://169.254.10.20"))
        assertFalse(RelayUrls.announcedOk("https://[fe80::1]/"))
        assertFalse(RelayUrls.announcedOk("https://"))
        assertEquals(listOf("https://a.example"), RelayUrls.announcedOnly(listOf("http://a.example", "https://a.example", "https://a.example")))
    }

    @Test fun cleartext_is_for_private_or_loopback_addresses_only() {
        assertTrue(RelayUrls.cleartextAllowed("http://192.168.4.2:8674"))
        assertTrue(RelayUrls.cleartextAllowed("http://127.0.0.1:8674"))
        assertFalse(RelayUrls.cleartextAllowed("http://relay.example.org:8674"))
        assertFalse(RelayUrls.cleartextAllowed("http://203.0.113.9:8674"))
    }

    @Test fun a_stored_public_http_address_upgrades_only_when_https_answers_and_the_relay_is_kept() {
        val stored = listOf("http://relay.example.org:8674", "http://192.168.4.2:8674")
        val up = RelayUrls.upgraded(stored) { it == "https://relay.example.org:8674" }
        assertEquals(listOf("https://relay.example.org:8674", "http://192.168.4.2:8674"), up)
        val viaDefaultPort = RelayUrls.upgraded(stored) { it == "https://relay.example.org" }
        assertEquals(listOf("https://relay.example.org", "http://192.168.4.2:8674"), viaDefaultPort)
        assertEquals("no answer: nothing is lost", stored, RelayUrls.upgraded(stored) { false })
        assertEquals(emptyList<String>(), RelayUrls.httpsCandidates("http://10.0.0.5:1"))
    }

    // ---- a relay's own interface document is remote data (audit F1) ----

    @Test fun `an announced relay's interface document cannot smuggle loopback, metadata or LAN addresses`() {
        val evil = listOf("http://127.0.0.1:9/x?", "http://169.254.169.254/latest", "https://192.168.1.5:8443", "https://localhost", "https://relay.example.org:8443")
        assertEquals(listOf("https://relay.example.org:8443"), RelayUrls.interfaceUrls(evil, ownerAdded = false))
        assertEquals(null, RelayUrls.interfaceDerp("https://10.0.0.1", ownerAdded = false))
        assertEquals("https://derp.example.org", RelayUrls.interfaceDerp("https://derp.example.org/", ownerAdded = false))
        // TURN goes through the predicate too (it did not before).
        assertEquals(listOf("turn:turn.example.org:3478"),
            RelayUrls.interfaceTurn(listOf("turn:127.0.0.1:3478", "turn:169.254.169.254", "turn:192.168.1.5:3478", "turns:localhost", "turn:turn.example.org:3478"), ownerAdded = false))
    }

    @Test fun `an owner-added relay may describe itself on the LAN but never at loopback or metadata`() {
        val doc = listOf("http://192.168.1.5:8674", "https://192.168.1.50:8443", "http://127.0.0.1:8674", "http://169.254.169.254/")
        assertEquals(listOf("http://192.168.1.5:8674", "https://192.168.1.50:8443"), RelayUrls.interfaceUrls(doc, ownerAdded = true))
        assertEquals(listOf("turn:192.168.1.5:3478"), RelayUrls.interfaceTurn(listOf("turn:192.168.1.5:3478", "turn:127.0.0.1", "turn:169.254.169.254"), ownerAdded = true))
    }

    @Test fun `a name that resolves to loopback, the LAN or metadata is refused unless the owner added the relay`() {
        fun refused(host: String, trusted: Boolean, vararg answers: String) = RelayUrls.refusedAnswer(host, trusted) { answers.toList() }
        assertEquals("127.0.0.1", refused("relay.example.org", false, "8.8.8.8", "127.0.0.1"))
        assertEquals("10.0.0.5", refused("relay.example.org", false, "10.0.0.5"))
        assertEquals("169.254.169.254", refused("relay.example.org", true, "169.254.169.254"))
        assertEquals(null, refused("relay.example.org", false, "8.8.8.8"))
        assertEquals(null, refused("nas.example.org", true, "192.168.1.9"))
        assertEquals(null, refused("localhost", false, "127.0.0.1"))
        // IP literals never reach a resolver.
        assertEquals(null, RelayUrls.refusedAnswer("127.0.0.1", false) { throw AssertionError("resolved a literal") })
        assertTrue(RelayUrls.isIpLiteral("10.0.0.5")); assertTrue(RelayUrls.isIpLiteral("[::1]")); assertFalse(RelayUrls.isIpLiteral("relay.example.org"))
    }
}

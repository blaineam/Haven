package com.blaineam.haven.core

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A relay's persisted config must survive a save/load round trip field for field. */
class RelayEntryCodecTest {
    private val hex = "ab".repeat(32)
    private val full = HavenNet.RelayEntry(
        hex = hex, name = "Home NAS", active = false, lastSeenMs = 1_700_000_000_000, isS3 = false,
        httpUrls = listOf("https://r.example", "http://10.0.0.5:8080"), httpToken = "tok", addedAtMs = 1_699_000_000_000,
        derpUrl = "https://derp.example", turnUrls = listOf("turn:t.example:3478"), turnUser = "haven", turnPass = "pw",
    )

    @Test fun every_field_round_trips() {
        assertEquals(full, RelayEntryCodec.decode(RelayEntryCodec.encode(full), nowMs = 1))
    }

    @Test fun empty_optionals_are_not_written() {
        val o = RelayEntryCodec.encode(HavenNet.RelayEntry(hex, "n", true, 5, false))
        for (k in listOf("httpUrls", "httpToken", "addedAtMs", "derpUrl", "turnUrls", "turnUser", "turnPass"))
            assertFalse("$k should be omitted", o.has(k))
        assertTrue(o.getBoolean("active"))
    }

    @Test fun a_minimal_record_takes_defaults_and_the_supplied_clock() {
        val e = RelayEntryCodec.decode(JSONObject().put("hex", hex), nowMs = 777)
        assertEquals("Relay · abababab…", e.name)
        assertTrue(e.active); assertEquals(777L, e.lastSeenMs); assertFalse(e.isS3)
        assertEquals(0L, e.addedAtMs); assertEquals("", e.derpUrl)
    }

    @Test fun s3_pseudo_relays_are_recognised_from_the_id() {
        val e = RelayEntryCodec.decode(JSONObject().put("hex", "s3:my-bucket"), 1)
        assertTrue(e.isS3)
        assertEquals("S3 · my-bucket", e.name)
        assertEquals("S3 · " + "x".repeat(16), RelayEntryCodec.shortName("s3:" + "x".repeat(40)))
    }

    @Test fun decode_cleans_stored_urls() {
        val o = JSONObject(RelayEntryCodec.encode(full).toString())
        o.put("derpUrl", " https://derp.example/ ")
        o.put("httpUrls", org.json.JSONArray(listOf("https://a", "", "https://b")))
        o.put("turnUrls", org.json.JSONArray(listOf("turn:a", "stun:b", "turns:c")))
        val e = RelayEntryCodec.decode(o, 1)
        assertEquals("https://derp.example", e.derpUrl)
        assertEquals(listOf("https://a", "https://b"), e.httpUrls)
        assertEquals(listOf("turn:a", "turns:c"), e.turnUrls)
    }

    @Test(expected = org.json.JSONException::class)
    fun a_record_without_an_id_is_corrupt() { RelayEntryCodec.decode(JSONObject().put("name", "x"), 1) }

    @Test fun provenance_round_trips_and_a_record_from_before_it_existed_is_settled_by_its_addresses() {
        TestAnnouncePolicy.install()
        assertFalse(RelayEntryCodec.decode(RelayEntryCodec.encode(full.copy(ownerAdded = false)), nowMs = 1).ownerAdded)
        assertTrue(RelayEntryCodec.decode(RelayEntryCodec.encode(full.copy(ownerAdded = true)), nowMs = 1).ownerAdded)
        fun legacy(vararg urls: String) = JSONObject().put("hex", hex).put("httpUrls", JSONArray(urls.toList()))
        // No key at all, no address: nothing to trust.
        assertFalse(RelayEntryCodec.decode(JSONObject().put("hex", hex), nowMs = 1).ownerAdded)
        // A public https address could have been taught by an announcement: not owner-added.
        assertFalse(RelayEntryCodec.decode(legacy("https://relay.example.org:8443"), nowMs = 1).ownerAdded)
        // A typed LAN / tailnet / plain-http relay keeps working.
        assertTrue(RelayEntryCodec.decode(legacy("http://192.168.1.20:8674"), nowMs = 1).ownerAdded)
        assertTrue(RelayEntryCodec.decode(legacy("https://100.101.102.103:8443"), nowMs = 1).ownerAdded)
        assertTrue(RelayEntryCodec.decode(legacy("https://relay.example.org:8443", "http://10.0.0.2:8674"), nowMs = 1).ownerAdded)
        // Once saved the choice is explicit, and a reload never re-derives it.
        val settled = RelayEntryCodec.encode(RelayEntryCodec.decode(legacy("https://relay.example.org:8443"), nowMs = 1))
        assertFalse(settled.getBoolean("ownerAdded"))
        assertFalse(RelayEntryCodec.decode(settled, nowMs = 1).ownerAdded)
    }

    @Test fun a_typed_tailnet_name_keeps_trust_and_a_public_name_is_marked_unsure_not_trusted() {
        TestAnnouncePolicy.install()
        fun legacy(vararg urls: String) = JSONObject().put("hex", hex).put("httpUrls", JSONArray(urls.toList()))
        // A MagicDNS name looks public but only resolves in a tailnet: the owner typed it, so it keeps working.
        val tail = RelayEntryCodec.decode(legacy("https://nas.tail1234.ts.net:8443"), nowMs = 1)
        assertTrue(tail.ownerAdded); assertFalse(tail.ownerTrustUnsure)
        // A public-looking name cannot be told from an announcement: announced, but marked so the owner can be asked.
        val named = RelayEntryCodec.decode(legacy("https://nas.example.org:8443"), nowMs = 1)
        assertFalse(named.ownerAdded); assertTrue(named.ownerTrustUnsure)
        // Neither flag is guessed for a LAN address (trusted) or an entry with no address.
        assertFalse(RelayEntryCodec.decode(legacy("http://192.168.1.20:8674"), nowMs = 1).ownerTrustUnsure)
        assertFalse(RelayEntryCodec.decode(JSONObject().put("hex", hex), nowMs = 1).ownerTrustUnsure)
        // Settled once: the flags are written, and a reload keeps them without re-deriving.
        val saved = RelayEntryCodec.encode(named)
        assertTrue(saved.getBoolean("ownerTrustUnsure")); assertFalse(saved.getBoolean("ownerAdded"))
        assertTrue(RelayEntryCodec.decode(saved, nowMs = 1).ownerTrustUnsure)
        // An explicit record never has the flag re-derived from its addresses.
        assertFalse(RelayEntryCodec.decode(RelayEntryCodec.encode(named.copy(ownerTrustUnsure = false)), nowMs = 1).ownerTrustUnsure)
        // A relay announced after the upgrade with a MagicDNS name is a plain announced entry: no trust, no flag.
        val announced = RelayEntryCodec.decode(RelayEntryCodec.encode(full.copy(ownerAdded = false, ownerTrustUnsure = false, httpUrls = listOf("https://other.tail9.ts.net"))), nowMs = 1)
        assertFalse(announced.ownerAdded); assertFalse(announced.ownerTrustUnsure)
    }

    @Test fun the_owner_is_asked_only_for_an_unsure_relay_whose_name_was_refused_for_a_private_answer() {
        TestAnnouncePolicy.install()
        val e = full.copy(ownerAdded = false, ownerTrustUnsure = true, active = true, httpUrls = listOf("https://nas.example.org:8443"))
        assertTrue(RelayUrls.awaitsOwnerDecision(e, setOf("nas.example.org")))
        assertFalse("nothing refused yet", RelayUrls.awaitsOwnerDecision(e, emptySet()))
        assertFalse(RelayUrls.awaitsOwnerDecision(e, setOf("other.example.org")))
        assertFalse(RelayUrls.awaitsOwnerDecision(e.copy(ownerTrustUnsure = false), setOf("nas.example.org")))
        assertFalse("already the owner's", RelayUrls.awaitsOwnerDecision(e.copy(ownerAdded = true), setOf("nas.example.org")))
        assertFalse(RelayUrls.awaitsOwnerDecision(e.copy(active = false), setOf("nas.example.org")))
        assertTrue(RelayUrls.refusedForPrivateAnswer("nas.example.org", listOf("8.8.8.8", "192.168.1.9")))
        assertFalse(RelayUrls.refusedForPrivateAnswer("nas.example.org", listOf("8.8.8.8")))
        assertFalse("an IP literal is not a name", RelayUrls.refusedForPrivateAnswer("192.168.1.9", listOf("192.168.1.9")))
    }
}

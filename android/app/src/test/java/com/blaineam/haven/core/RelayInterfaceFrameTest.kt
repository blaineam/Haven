package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Test

class RelayInterfaceFrameTest {
    private fun entry(hex: String, owner: Boolean, urls: List<String> = listOf("https://r.example"), token: String = "t",
                      active: Boolean = true, s3: Boolean = false) =
        HavenNet.RelayEntry(hex = hex, name = "r", active = active, lastSeenMs = 1, isS3 = s3, httpUrls = urls, httpToken = token, ownerAdded = owner)

    @Test fun only_relays_the_owner_added_are_sent_to_my_other_devices() {
        val a = "a".repeat(64); val b = "b".repeat(64); val c = "c".repeat(64); val d = "d".repeat(64)
        val entries = mapOf(
            a to entry(a, owner = true, urls = listOf("http://192.168.1.5:8674")),
            b to entry(b, owner = false),                         // introduced by a circle announcement
            c to entry(c, owner = true, active = false),
            d to entry(d, owner = true, token = ""),
        )
        assertEquals(listOf(a), RelayInterfaceFrame.sendable(entries))
    }

    @Test fun an_announced_relay_is_never_sent_however_many_urls_it_has() {
        val b = "b".repeat(64)
        assertEquals(emptyList<String>(), RelayInterfaceFrame.sendable(mapOf(b to entry(b, owner = false, urls = listOf("https://a.example", "https://b.example")))))
    }
}

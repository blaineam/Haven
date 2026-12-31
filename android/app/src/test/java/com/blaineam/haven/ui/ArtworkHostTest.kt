package com.blaineam.haven.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Album art loads with no tap, from a URL somebody else wrote: only Apple's image hosts are asked. */
class ArtworkHostTest {
    private val apple = "https://is1-ssl.mzstatic.com/image/thumb/Music/a.jpg/300x300bb.jpg"

    @Test fun `takes Apple's image hosts over https`() {
        assertTrue(LinkSafety.isAppleArtwork(apple))
        assertTrue(LinkSafety.isAppleArtwork("https://mzstatic.com/a.jpg"))
        assertTrue(LinkSafety.isAppleArtwork("https://IS1-SSL.MZSTATIC.COM/a.jpg"))
    }

    @Test fun `refuses every other host, however it is dressed`() {
        for (u in listOf(
            null, "", "start:1200", "http://is1-ssl.mzstatic.com/a.jpg", "https://example.com/a.jpg",
            "https://notmzstatic.com/a.jpg", "https://mzstatic.com.example.com/a.jpg",
            "https://is1.mzstatic.com@example.com/a.jpg", "https://example.com\\@is1.mzstatic.com/a.jpg",
            "https://example.com/?x=.mzstatic.com", "https://example.com#.mzstatic.com",
            "https://is1.mzstatic.com:8443/a.jpg", "https://93.184.216.34/a.jpg",
        )) assertFalse("$u", LinkSafety.isAppleArtwork(u))
    }

    @Test fun `falls back to this device's own lookup`() {
        assertEquals(apple, LinkSafety.artworkUrl(apple, "https://is2-ssl.mzstatic.com/b.jpg"))
        assertEquals(apple, LinkSafety.artworkUrl("https://example.com/a.jpg", apple))
        assertEquals(apple, LinkSafety.artworkUrl("", apple))
        assertNull(LinkSafety.artworkUrl("https://example.com/a.jpg", null))
    }

    @Test fun `reads past a story's start time`() {
        assertEquals(apple, LinkSafety.artworkUrl("start:42000;$apple"))
        assertEquals("a start time alone uses the lookup", apple, LinkSafety.artworkUrl("start:42000", apple))
        assertNull(LinkSafety.artworkUrl("start:42000;https://example.com/a.jpg"))
    }

    @Test fun `a host that isn't allowed is never contacted`() {
        var asked = 0
        assertNull(LinkSafety.openVetted("https://127.0.0.1/a.jpg", 10, "image/*") { asked++; false })
        assertEquals(1, asked)
    }
}

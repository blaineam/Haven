package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Test

class LicenseNoticesTest {
    @Test fun chunksRoundTripExactly() {
        val text = (1..103).joinToString("\n") { "line $it" }
        val chunks = LicenseNotices.chunk(text, 40)
        assertEquals(3, chunks.size)
        assertEquals(text, chunks.joinToString("\n"))
    }

    @Test fun blankLinesSurvive() {
        val text = "a\n\n\nb"
        assertEquals(text, LicenseNotices.chunk(text, 2).joinToString("\n"))
    }
}

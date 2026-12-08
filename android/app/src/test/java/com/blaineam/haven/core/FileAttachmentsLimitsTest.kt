package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream

class FileAttachmentsLimitsTest {
    @Test fun copy_stops_once_the_output_passes_the_cap() {
        val out = ByteArrayOutputStream()
        assertFalse(FileAttachments.copyBounded(ByteArrayInputStream(ByteArray(200_000)), out, 100_000))
        assertTrue(out.size() <= 100_000 + 64 * 1024)
    }

    @Test fun copy_within_the_cap_is_complete() {
        val out = ByteArrayOutputStream()
        assertTrue(FileAttachments.copyBounded(ByteArrayInputStream(ByteArray(50_000) { 7 }), out, 100_000))
        assertEquals(50_000, out.size())
    }
}

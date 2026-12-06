package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream

/** Animated-image detection and loop length from raw bytes (synthetic minimal files). */
class AnimatedSniffTest {
    /** A GIF with [delaysCs].size 1x1 frames, one graphic-control delay each. */
    private fun gif(vararg delaysCs: Int): ByteArray {
        val o = ByteArrayOutputStream()
        o.write("GIF89a".toByteArray())
        o.write(byteArrayOf(1, 0, 1, 0, 0x80.toByte(), 0, 0))       // 1x1, global table of 2 colours
        o.write(byteArrayOf(0, 0, 0, 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte()))
        for (d in delaysCs) {
            o.write(byteArrayOf(0x21, 0xF9.toByte(), 4, 0, (d and 0xFF).toByte(), (d shr 8).toByte(), 0, 0))
            o.write(byteArrayOf(0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0))      // image descriptor, no local table
            o.write(byteArrayOf(2, 2, 0x44, 0x01, 0))                  // LZW min size, one sub-block, terminator
        }
        o.write(0x3B)
        return o.toByteArray()
    }

    @Test fun gif_frames_decide_animation_and_delays_sum_to_the_loop() {
        assertTrue(AnimatedSniff.isAnimated(gif(10, 10)))
        assertFalse(AnimatedSniff.isAnimated(gif(10)))
        assertEquals(300L, AnimatedSniff.loopMillis(gif(10, 20)))
        // 0 / 1 cs delays play at the browser-standard 100 ms.
        assertEquals(200L, AnimatedSniff.loopMillis(gif(0, 1)))
    }

    private fun le32(n: Int) = byteArrayOf(n.toByte(), (n shr 8).toByte(), (n shr 16).toByte(), (n shr 24).toByte())
    private fun webp(animated: Boolean, vararg durations: Int): ByteArray {
        val o = ByteArrayOutputStream()
        val body = ByteArrayOutputStream()
        body.write("WEBP".toByteArray())
        body.write("VP8X".toByteArray()); body.write(le32(10))
        body.write(byteArrayOf(if (animated) 0x02 else 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        for (d in durations) {
            body.write("ANMF".toByteArray()); body.write(le32(16))
            body.write(ByteArray(12)); body.write(byteArrayOf(d.toByte(), (d shr 8).toByte(), 0)); body.write(0)
        }
        o.write("RIFF".toByteArray()); o.write(le32(body.size())); o.write(body.toByteArray())
        return o.toByteArray()
    }

    @Test fun webp_flag_and_frame_durations() {
        assertTrue(AnimatedSniff.isAnimated(webp(true, 80, 120)))
        assertFalse(AnimatedSniff.isAnimated(webp(false)))
        assertEquals(200L, AnimatedSniff.loopMillis(webp(true, 80, 120)))
    }

    private fun be32(n: Int) = byteArrayOf((n shr 24).toByte(), (n shr 16).toByte(), (n shr 8).toByte(), n.toByte())
    private fun chunk(tag: String, data: ByteArray): ByteArray = be32(data.size) + tag.toByteArray() + data + ByteArray(4)
    private fun fctl(num: Int, den: Int) = chunk("fcTL", ByteArray(20) + byteArrayOf((num shr 8).toByte(), num.toByte(), (den shr 8).toByte(), den.toByte(), 0, 0))
    private val sig = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)

    @Test fun apng_needs_actl_before_idat() {
        val anim = sig + chunk("IHDR", ByteArray(13)) + chunk("acTL", be32(2) + be32(0)) +
            fctl(1, 10) + chunk("IDAT", ByteArray(2)) + fctl(1, 10) + chunk("IEND", ByteArray(0))
        val still = sig + chunk("IHDR", ByteArray(13)) + chunk("IDAT", ByteArray(2)) + chunk("IEND", ByteArray(0))
        assertTrue(AnimatedSniff.isAnimated(anim))
        assertFalse(AnimatedSniff.isAnimated(still))
        assertEquals(200L, AnimatedSniff.loopMillis(anim))
    }

    @Test fun junk_and_truncated_files_are_not_animated_and_never_throw() {
        assertFalse(AnimatedSniff.isAnimated(ByteArray(0)))
        assertFalse(AnimatedSniff.isAnimated("not an image at all, just text".toByteArray()))
        assertFalse(AnimatedSniff.isAnimated(gif(10, 10).copyOf(20)))
        assertEquals(0L, AnimatedSniff.loopMillis(ByteArray(8)))
    }
}

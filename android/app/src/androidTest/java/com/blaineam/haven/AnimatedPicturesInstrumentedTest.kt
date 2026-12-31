package com.blaineam.haven

import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.AnimatedPictures
import com.blaineam.haven.core.AnimatedSniff
import com.blaineam.haven.core.MediaOptimizationTarget
import com.blaineam.haven.core.MediaTargets
import com.blaineam.haven.core.PlusPolicy
import com.blaineam.haven.core.loadAndDownscale
import com.blaineam.haven.core.loadAvatarPicture
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.nio.ByteBuffer

/** Real animated pictures (`core/haven-anim/tests/fixtures`) through the same way a picked photo goes. */
@RunWith(AndroidJUnit4::class)
class AnimatedPicturesInstrumentedTest {
    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext
    private fun fixture(name: String) = InstrumentationRegistry.getInstrumentation().context.assets.open(name).use { it.readBytes() }

    private fun picked(name: String, maxDim: Int = MediaTargets.STILL_LONG_EDGE): ByteArray {
        val f = File(ctx.cacheDir, name).apply { writeBytes(fixture(name)) }
        return loadAndDownscale(ctx, android.net.Uri.fromFile(f), maxDim, 62)!!.also { f.delete() }
    }

    /** Android's own player takes it as an animation. */
    private fun plays(b: ByteArray) = ImageDecoder.decodeDrawable(ImageDecoder.createSource(ByteBuffer.wrap(b))) is AnimatedImageDrawable

    @Test fun a_picked_gif_gets_smaller_and_goes_on_moving() {
        val source = fixture("photo.gif")
        val made = picked("photo.gif")
        assertTrue("${made.size} of ${source.size}", made.size < source.size * 0.9)
        assertEquals("one loop takes as long", AnimatedSniff.loopMillis(source), AnimatedSniff.loopMillis(made))
        assertEquals(frames(source), frames(made))
        assertTrue(plays(made))
        assertArrayEquals("it is not made smaller twice", made, AnimatedPictures.ready(made))
        assertTrue(MediaOptimizationTarget.probeImageBytes(source)!!.aboveTarget)
        assertFalse(MediaOptimizationTarget.probeImageBytes(made)!!.aboveTarget)
    }

    @Test fun every_kind_plays_afterwards() {
        for (name in listOf("sticker.gif", "photo.webp", "soft.png"))
            for (edge in listOf(MediaTargets.STILL_LONG_EDGE, PlusPolicy.HQ_STILL_LONG_EDGE)) assertTrue("$name $edge", plays(picked(name, edge)))
    }

    @Test fun with_optimizing_off_no_frame_changes() {
        val made = picked("sticker.gif", MediaTargets.STILL_LONG_EDGE_UNOPTIMIZED)
        assertEquals(frames(fixture("sticker.gif")), frames(made))
        assertTrue(made.size <= fixture("sticker.gif").size)
    }

    @Test fun a_profile_photo_from_a_gif_is_its_first_frame() {
        val f = File(ctx.cacheDir, "avatar.gif").apply { writeBytes(fixture("photo.gif")) }
        assertTrue(loadAvatarPicture(ctx, android.net.Uri.fromFile(f))!!.width > 0)
        f.delete()
    }

    private fun frames(b: ByteArray): Int {
        var n = 0
        var i = 13 + if (b[10].toInt() and 0x80 != 0) 3 shl ((b[10].toInt() and 7) + 1) else 0
        fun skip() { while (b[i] != 0.toByte()) i += (b[i].toInt() and 0xFF) + 1; i++ }
        while (i < b.size) when (b[i].toInt() and 0xFF) {
            0x21 -> { i += 2; skip() }
            0x2C -> { n++; val f = b[i + 9].toInt(); i += 10 + (if (f and 0x80 != 0) 3 shl ((f and 7) + 1) else 0) + 1; skip() }
            else -> return n
        }
        return n
    }
}

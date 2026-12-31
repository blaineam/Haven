package com.blaineam.haven.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.haven_ffi.AnimatedImageFfi

/** What happens with an animated picture before it is shared. The shrinking itself is tested in `core/haven-anim` and, on a
 *  device, in `AnimatedPicturesInstrumentedTest`. */
class AnimatedPicturesTest {
    private val source = ByteArray(900) { 7 }

    @Test fun the_smaller_one_is_shared() {
        assertArrayEquals(byteArrayOf(1), AnimatedPictures.ready(source, most = 1000) { _, _, _ -> AnimatedImageFfi.Smaller(byteArrayOf(1)) })
        assertArrayEquals(byteArrayOf(2), AnimatedPictures.ready(source, most = 1000) { _, _, _ -> AnimatedImageFfi.Kept(byteArrayOf(2)) })
        assertNull(AnimatedPictures.ready(source, most = 1000) { _, _, _ -> AnimatedImageFfi.TooLarge })
    }

    @Test fun one_that_cant_be_made_smaller_is_shared_as_it_is_and_never_as_a_still() {
        assertArrayEquals(source, AnimatedPictures.ready(source, most = 1000) { _, _, _ -> error("broken") })
        assertArrayEquals(source, AnimatedPictures.ready(source, most = 1000) { _, _, _ -> AnimatedImageFfi.Still })
        assertNull(AnimatedPictures.ready(source, most = 800) { _, _, _ -> error("broken") })
    }

    @Test fun the_settings_for_photos_count_for_it_too() {
        assertEquals(AnimatedPictures.Want.SMALLER, AnimatedPictures.want(MediaTargets.STILL_LONG_EDGE))
        assertEquals(AnimatedPictures.Want.HIGH_QUALITY, AnimatedPictures.want(PlusPolicy.HQ_STILL_LONG_EDGE))
        assertEquals(AnimatedPictures.Want.AS_IT_IS, AnimatedPictures.want(MediaTargets.STILL_LONG_EDGE_UNOPTIMIZED))
    }

    @Test fun one_that_haven_made_is_not_offered_again() {
        val made = "GIF89a".toByteArray() + ByteArray(20) + "HAVENGIF1.0".toByteArray() + ByteArray(20)
        assertTrue(AnimatedPictures.isMarked(made))
        assertFalse(AnimatedPictures.isMarked("GIF89a".toByteArray() + ByteArray(5000)))
        assertFalse(AnimatedPictures.isMarked(ByteArray(3)))
        fun offered(bytes: Long, mime: String, marked: Boolean) = MediaOptimizationTarget.judgeAnimated(bytes, 640, 360, mime, marked)!!.aboveTarget
        assertTrue(offered(5_000_000, "image/gif", false))
        assertFalse(offered(5_000_000, "image/gif", true))
        assertFalse(offered(100_000, "image/gif", false))
        assertTrue(offered(5_000_000, "image/webp", false))
        assertFalse(offered(1_500_000, "image/webp", false))
        assertTrue(offered(1_500_000, "image/png", false))
    }
}

package com.blaineam.haven.core

import uniffi.haven_ffi.AnimatedImageFfi

/** Animated pictures as they are shared: all their frames and their timing, fewer bytes, never a still. */
object AnimatedPictures {
    /** What a picked one may weigh before it is made to fit. */
    const val SOURCE_BYTES = 64L * 1024 * 1024
    /** In a GIF that Haven made smaller (`haven_anim::clean::MARK`): nothing is left to win from it. */
    private val MARK = "HAVENGIF1.0".toByteArray(Charsets.US_ASCII)
    /** An animated WebP up to this size is left alone. */
    const val WEBP_BYTES = 2_000_000L

    enum class Want { AS_IT_IS, SMALLER, HIGH_QUALITY }

    /** The settings of a photo ([MediaTargets], [PlusPolicy]) say what an animated picture in its place is to become. */
    fun want(maxDim: Int): Want = when {
        maxDim >= MediaTargets.STILL_LONG_EDGE_UNOPTIMIZED -> Want.AS_IT_IS
        maxDim >= PlusPolicy.HQ_STILL_LONG_EDGE -> Want.HIGH_QUALITY
        else -> Want.SMALLER
    }

    /** [raw] ready to share, or null when it is over [most] whatever is done. Takes seconds: never on main. */
    fun ready(
        raw: ByteArray, want: Want = Want.SMALLER, most: Long = EmojiCaps.GIF_COMMENT_BYTES,
        prepare: (ByteArray, Want, Long) -> AnimatedImageFfi = ::native,
    ): ByteArray? = when (val made = runCatching { prepare(raw, want, most) }.getOrNull()) {
        is AnimatedImageFfi.Kept -> made.data
        is AnimatedImageFfi.Smaller -> made.data
        is AnimatedImageFfi.TooLarge -> null
        else -> raw.takeIf { it.size <= most }       // it can't be done: as it is, moving
    }

    private fun native(raw: ByteArray, want: Want, most: Long): AnimatedImageFfi =
        uniffi.haven_ffi.animatedImagePrepare(raw, want != Want.AS_IT_IS, want == Want.HIGH_QUALITY, most.toULong())

    fun isMarked(b: ByteArray): Boolean {
        if (b.size < 6 || b[0] != 'G'.code.toByte()) return false
        return (0..minOf(b.size, 4096) - MARK.size).any { i -> MARK.indices.all { b[i + it] == MARK[it] } }
    }
}

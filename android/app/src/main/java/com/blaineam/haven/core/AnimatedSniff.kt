package com.blaineam.haven.core

/**
 * Is this image animated, and how long is one loop? Decided from the bytes alone — GIF with ≥ 2
 * frames, WebP with the animation flag, PNG with an `acTL` chunk before its first `IDAT` (APNG) —
 * because a media ref carries no format. Pure; the playback side lives in AnimationPolicy / UI.
 */
object AnimatedSniff {
    fun isAnimated(b: ByteArray): Boolean = when {
        isGif(b) -> gifFrames(b) >= 2
        isWebp(b) -> webpAnimated(b)
        isPng(b) -> apngFrames(b) >= 2
        else -> false
    }

    /** One loop in ms (≥ 1 frame's worth; 0 when unknown / not animated). */
    fun loopMillis(b: ByteArray): Long = when {
        isGif(b) -> gifLoopMs(b)
        isWebp(b) -> webpLoopMs(b)
        isPng(b) -> apngLoopMs(b)
        else -> 0L
    }

    private fun isGif(b: ByteArray) = b.size > 13 && b[0] == 'G'.code.toByte() && b[1] == 'I'.code.toByte() &&
        b[2] == 'F'.code.toByte() && b[3] == '8'.code.toByte()
    private fun isWebp(b: ByteArray) = b.size > 30 && str(b, 0, 4) == "RIFF" && str(b, 8, 4) == "WEBP"
    private val PNG_SIG = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    private fun isPng(b: ByteArray) = b.size > 16 && PNG_SIG.indices.all { b[it] == PNG_SIG[it] }

    private fun str(b: ByteArray, off: Int, n: Int) =
        if (off + n <= b.size) String(b, off, n, Charsets.ISO_8859_1) else ""
    private fun u16le(b: ByteArray, o: Int) = (b[o].toInt() and 0xFF) or ((b[o + 1].toInt() and 0xFF) shl 8)
    private fun u24le(b: ByteArray, o: Int) = u16le(b, o) or ((b[o + 2].toInt() and 0xFF) shl 16)
    private fun u32be(b: ByteArray, o: Int): Long =
        ((b[o].toLong() and 0xFF) shl 24) or ((b[o + 1].toLong() and 0xFF) shl 16) or
            ((b[o + 2].toLong() and 0xFF) shl 8) or (b[o + 3].toLong() and 0xFF)
    private fun u32le(b: ByteArray, o: Int): Long = u16le(b, o).toLong() or (u16le(b, o + 2).toLong() shl 16)

    // ---- GIF: walk the block structure -------------------------------------------------------
    private class GifWalk(val frames: Int, val delaysCs: List<Int>)

    private fun walkGif(b: ByteArray): GifWalk {
        var p = 13
        val packed = b[10].toInt() and 0xFF
        if (packed and 0x80 != 0) p += 3 * (1 shl ((packed and 7) + 1))
        var frames = 0
        val delays = ArrayList<Int>()
        var pendingDelay = 0
        fun skipSubBlocks() {
            while (p < b.size) {
                val n = b[p].toInt() and 0xFF
                p += 1 + n
                if (n == 0) return
            }
        }
        while (p < b.size) {
            when (b[p].toInt() and 0xFF) {
                0x3B -> break
                0x21 -> {
                    if (p + 2 >= b.size) break
                    val label = b[p + 1].toInt() and 0xFF
                    if (label == 0xF9 && p + 5 < b.size) pendingDelay = u16le(b, p + 4)
                    p += 2
                    skipSubBlocks()
                }
                0x2C -> {
                    if (p + 10 >= b.size) break
                    frames++
                    delays += pendingDelay
                    pendingDelay = 0
                    val lp = b[p + 9].toInt() and 0xFF
                    p += 10
                    if (lp and 0x80 != 0) p += 3 * (1 shl ((lp and 7) + 1))
                    p += 1                 // LZW minimum code size
                    skipSubBlocks()
                }
                else -> break
            }
        }
        return GifWalk(frames, delays)
    }

    private fun gifFrames(b: ByteArray) = runCatching { walkGif(b).frames }.getOrDefault(0)
    private fun gifLoopMs(b: ByteArray): Long = runCatching {
        // Browsers treat a 0 / 1 cs delay as 100 ms; so does the platform decoder.
        walkGif(b).delaysCs.sumOf { (if (it <= 1) 10 else it).toLong() } * 10
    }.getOrDefault(0L)

    // ---- WebP: VP8X animation flag + ANMF durations ------------------------------------------
    private fun webpAnimated(b: ByteArray): Boolean =
        str(b, 12, 4) == "VP8X" && b.size > 20 && (b[20].toInt() and 0x02) != 0

    private fun webpLoopMs(b: ByteArray): Long = runCatching {
        var p = 12
        var total = 0L
        while (p + 8 <= b.size) {
            val tag = str(b, p, 4)
            val size = u32le(b, p + 4)
            if (tag == "ANMF" && p + 8 + 16 <= b.size) total += maxOf(u24le(b, p + 8 + 12), 1)
            p += 8 + size.toInt() + (size.toInt() and 1)
        }
        total
    }.getOrDefault(0L)

    // ---- APNG: acTL before IDAT; fcTL delays ---------------------------------------------------
    private fun apngFrames(b: ByteArray): Int = runCatching {
        var p = 8
        while (p + 12 <= b.size) {
            val len = u32be(b, p).toInt()
            when (str(b, p + 4, 4)) {
                "acTL" -> return@runCatching u32be(b, p + 8).toInt()
                "IDAT", "IEND" -> return@runCatching 0
            }
            p += 12 + len
        }
        0
    }.getOrDefault(0)

    private fun apngLoopMs(b: ByteArray): Long = runCatching {
        var p = 8
        var total = 0L
        while (p + 12 <= b.size) {
            val len = u32be(b, p).toInt()
            if (str(b, p + 4, 4) == "fcTL" && p + 8 + 24 <= b.size) {
                val num = (b[p + 8 + 20].toInt() and 0xFF) shl 8 or (b[p + 8 + 21].toInt() and 0xFF)
                var den = (b[p + 8 + 22].toInt() and 0xFF) shl 8 or (b[p + 8 + 23].toInt() and 0xFF)
                if (den == 0) den = 100
                total += maxOf(num * 1000L / den, 10L)
            }
            p += 12 + len
        }
        total
    }.getOrDefault(0L)
}

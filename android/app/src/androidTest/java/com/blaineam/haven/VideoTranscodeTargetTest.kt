package com.blaineam.haven

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.MediaOptimizationTarget
import com.blaineam.haven.core.MediaTargets
import com.blaineam.haven.core.VideoLook
import com.blaineam.haven.core.readVideoBytes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/**
 * Runs the REAL transcode against a REAL file and reports what it produced.
 *
 * This test exists because of a specific failure: Apple's rewritten encoder was wired into the
 * posting path without ever being executed, and it deadlocked on every clip with an audio track.
 * Recording and attaching video were completely broken until someone noticed. "It compiles" and
 * "the constants look right" are not evidence about a codec pipeline.
 *
 * The fixture is deliberately NOISY. Flat or slowly-varying frames compress to almost nothing no
 * matter what bitrate you ask for, so a before/after comparison built on them would show a
 * spectacular ratio that proves only that solid colours are cheap. Noise forces the encoder to
 * actually spend its budget, which is the only way the 8 Mbps → 4.5 Mbps change shows up as bytes.
 *
 * Numbers are printed, not just asserted, so the actual measurement is visible in the log.
 */
@RunWith(AndroidJUnit4::class)
class VideoTranscodeTargetTest {

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    /** The shared fixture builder — see [TestVideoFixture] for why the content looks the way it does. */
    private fun makeSourceVideo(dst: File, w: Int, h: Int, frames: Int, srcBitrate: Int, rotation: Int) =
        TestVideoFixture.make(dst, w, h, frames, srcBitrate, rotation)

    private class Shape(val bytes: Long, val w: Int, val h: Int, val ms: Long, val rotation: Int, val mime: String) {
        val bitrate get() = if (ms > 0) (bytes * 8 * 1000 / ms).toInt() else 0
        override fun toString() =
            "%.2f MB · %dx%d · %.2fs · %d kbps · rot %d · %s"
                .format(bytes / 1_048_576.0, w, h, ms / 1000.0, bitrate / 1000, rotation, mime)
    }

    private fun shapeOf(f: File): Shape =
        android.media.MediaMetadataRetriever().use { r ->
            r.setDataSource(f.absolutePath)
            fun meta(k: Int) = r.extractMetadata(k)
            var mime = "?"
            val ex = android.media.MediaExtractor().apply { setDataSource(f.absolutePath) }
            for (i in 0 until ex.trackCount) {
                val m = ex.getTrackFormat(i).getString(android.media.MediaFormat.KEY_MIME) ?: continue
                if (m.startsWith("video/")) { mime = m; break }
            }
            ex.release()
            Shape(
                bytes = f.length(),
                w = meta(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0,
                h = meta(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0,
                ms = meta(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0,
                rotation = meta(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0,
                mime = mime,
            )
        }

    /** True if `moov` precedes `mdat` — i.e. a streaming player can start before the last byte. */
    private fun isFaststart(f: File): Boolean {
        val b = f.readBytes()
        var p = 0
        var moovAt = -1
        var mdatAt = -1
        while (p + 8 <= b.size) {
            var size = ((b[p].toLong() and 0xFF) shl 24 or ((b[p + 1].toLong() and 0xFF) shl 16) or
                ((b[p + 2].toLong() and 0xFF) shl 8) or (b[p + 3].toLong() and 0xFF)).toInt()
            val type = String(b, p + 4, 4, Charsets.US_ASCII)
            if (size == 1) size = java.nio.ByteBuffer.wrap(b, p + 8, 8).long.toInt()
            if (size == 0) size = b.size - p
            if (size < 8) break
            if (type == "moov" && moovAt < 0) moovAt = p
            if (type == "mdat" && mdatAt < 0) mdatAt = p
            p += size
        }
        return moovAt in 0 until (if (mdatAt < 0) Int.MAX_VALUE else mdatAt)
    }

    /** Top-level box order as text, e.g. "ftyp(32) mdat(120344) moov(4102)". Evidence, not inference. */
    private fun boxOrder(f: File): String {
        val b = f.readBytes()
        val sb = StringBuilder()
        var p = 0
        while (p + 8 <= b.size) {
            var size = ((b[p].toLong() and 0xFF) shl 24 or ((b[p + 1].toLong() and 0xFF) shl 16) or
                ((b[p + 2].toLong() and 0xFF) shl 8) or (b[p + 3].toLong() and 0xFF)).toInt()
            val type = String(b, p + 4, 4, Charsets.US_ASCII)
            if (size == 1) size = java.nio.ByteBuffer.wrap(b, p + 8, 8).long.toInt()
            if (size == 0) size = b.size - p
            if (size < 8) { sb.append("<bad size $size at $p>"); break }
            sb.append(type).append('(').append(size).append(") ")
            p += size
        }
        return sb.toString().trim()
    }

    private fun log(msg: String) = android.util.Log.i("TranscodeTarget", msg)

    /**
     * The headline: a fat 1080p original goes through the real posting path and comes out at the
     * target. Every number below is measured from the bytes the app would actually seal and send.
     */
    @Test
    fun a1080pOriginalIsReencodedToTheExplicitBitrate() {
        val src = File(ctx.cacheDir, "tt-src.mp4")
        // 4 seconds of noisy 1080p asking for 12 Mbps — the shape of a phone camera original.
        makeSourceVideo(src, 1920, 1080, frames = 120, srcBitrate = 12_000_000, rotation = 0)
        val before = shapeOf(src)
        log("BEFORE  $before")
        assertTrue("fixture must be substantial or the comparison is vacuous, was $before",
            before.bytes > 1_000_000)

        val out = readVideoBytes(ctx, android.net.Uri.fromFile(src))
        assertNotNull("readVideoBytes returned nothing — the transcode path failed outright", out)
        val dst = File(ctx.cacheDir, "tt-out.mp4").apply { writeBytes(out!!) }
        val after = shapeOf(dst)
        log("AFTER   $after")
        log("RATIO   %.2f MB -> %.2f MB (%.0f%% of original)".format(
            before.bytes / 1_048_576.0, after.bytes / 1_048_576.0,
            100.0 * after.bytes / before.bytes))
        log("FASTSTART src=${isFaststart(src)} out=${isFaststart(dst)}")

        assertEquals("must be H.264 — Android-decodable everywhere", "video/avc", after.mime)
        assertTrue("must not exceed the 1080p box, was ${after.w}x${after.h}",
            maxOf(after.w, after.h) <= MediaTargets.VIDEO_LONG_EDGE &&
                minOf(after.w, after.h) <= MediaTargets.VIDEO_SHORT_EDGE)
        assertTrue("duration must survive: ${before.ms}ms -> ${after.ms}ms",
            kotlin.math.abs(before.ms - after.ms) < 500)
        assertTrue("output must be smaller than a 12 Mbps original, got $after",
            after.bytes < before.bytes)
        // The encoder averages TOWARDS its ask, so the transcode measures the result and encodes
        // again for less until it is under the overall ceiling. What comes out must therefore read
        // as at target to the re-optimize probe — not merely "well under the old 8 Mbps".
        assertTrue("overall rate ${after.bitrate / 1000} kbps must be under the " +
            "${MediaOptimizationTarget.videoBitrateCeiling(after.ms / 1000.0) / 1000} kbps re-optimize line",
            after.bitrate <= MediaOptimizationTarget.videoBitrateCeiling(after.ms / 1000.0))
        assertTrue("transcoded output must be faststart (moov before mdat)", isFaststart(dst))

        src.delete(); dst.delete()
    }

    /**
     * The faststart relocation running on genuine MediaMuxer output, not the synthetic boxes the
     * JVM unit test builds. MediaMuxer always writes moov last, so the source proves the problem is
     * real and the output proves we fixed it.
     */
    @Test
    fun muxerOutputIsRewrittenIndexFirst() {
        val src = File(ctx.cacheDir, "fs-src.mp4")
        makeSourceVideo(src, 640, 480, frames = 30, srcBitrate = 2_000_000, rotation = 0)
        log("MediaMuxer source boxes: ${boxOrder(src)}")
        log("MediaMuxer source faststart? ${isFaststart(src)}")

        val out = readVideoBytes(ctx, android.net.Uri.fromFile(src))!!
        val dst = File(ctx.cacheDir, "fs-out.mp4").apply { writeBytes(out) }
        log("transcoded output boxes: ${boxOrder(dst)}")
        log("transcoded output faststart? ${isFaststart(dst)}")

        // The REQUIREMENT is the postcondition, not the mechanism: whatever the platform's muxer
        // does, the bytes we seal and send must be index-first. If MediaMuxer already emits them
        // that way, Mp4Faststart correctly no-ops and this still holds.
        assertTrue("output must be index-first (moov before mdat)", isFaststart(dst))
        assertEquals("and still decodable", "video/avc", shapeOf(dst).mime)
        src.delete(); dst.delete()
    }

    /**
     * Portrait clips must still play upright. Android does NOT bake rotation into pixels (see
     * MediaTargets) — it carries the standard MP4 display matrix — so the assertion is that the
     * hint SURVIVES the transcode. If it were dropped, every portrait video would arrive sideways.
     */
    @Test
    fun portraitRotationSurvivesTheTranscode() {
        val src = File(ctx.cacheDir, "rot-src.mp4")
        makeSourceVideo(src, 1280, 720, frames = 30, srcBitrate = 4_000_000, rotation = 90)
        val before = shapeOf(src)
        log("ROT BEFORE $before")
        assertEquals("fixture must carry a rotation or the test is vacuous", 90, before.rotation)

        val out = readVideoBytes(ctx, android.net.Uri.fromFile(src))!!
        val dst = File(ctx.cacheDir, "rot-out.mp4").apply { writeBytes(out) }
        val after = shapeOf(dst)
        log("ROT AFTER  $after")
        assertEquals("rotation hint must survive — otherwise portrait plays sideways",
            90, after.rotation)
        src.delete(); dst.delete()
    }

    /** When each frame is shown, in microseconds, by decoding order of the file. */
    private fun frames(f: File): List<Long> {
        val ex = android.media.MediaExtractor().apply { setDataSource(f.absolutePath) }
        try {
            for (i in 0 until ex.trackCount)
                if (ex.getTrackFormat(i).getString(android.media.MediaFormat.KEY_MIME)?.startsWith("video/") == true) ex.selectTrack(i)
            val out = ArrayList<Long>()
            while (ex.sampleTime >= 0) { out += ex.sampleTime; if (!ex.advance()) break }
            return out.sorted()
        } finally { ex.release() }
    }

    /**
     * A long video is made smaller in pieces that are kept, so that ending Haven costs one piece and not the whole
     * video. Nobody may be able to tell from the result, and nothing is done twice.
     */
    @Test
    fun aVideoStoppedHalfwayGoesOnWhereItWasAndComesOutWhole() {
        val src = File(ctx.cacheDir, "pc-src.mp4")
        makeSourceVideo(src, 640, 360, frames = 34 * 30, srcBitrate = 6_000_000, rotation = 90)
        val work = File(ctx.cacheDir, "pc-work").apply { deleteRecursively() }
        class Ended : RuntimeException()
        val uri = android.net.Uri.fromFile(src)
        // Ended in the middle of the third piece.
        try {
            readVideoBytes(ctx, uri, work = work, refuseFullSize = { throw Ended() }) { p -> if (p != null && p.percent >= 70) throw Error("ended") }
            org.junit.Assert.fail("it was not interrupted")
        } catch (_: Ended) {}
        val kept = listOf(0, 1).map { File(work, "piece-$it.mp4") }
        assertTrue("what was finished is kept", kept.all { it.isFile })
        val before = kept.map { it.lastModified() }
        var first = -1
        val out = readVideoBytes(ctx, uri, work = work) { p -> if (p != null && first < 0 && p.percent > 0) first = p.percent }
        val dst = File(ctx.cacheDir, "pc-out.mp4").apply { writeBytes(out!!) }
        assertEquals("nothing was done twice", before, kept.map { it.lastModified() })
        assertTrue("the bar goes on from there, was $first", first >= 55)
        val shape = shapeOf(dst)
        log("PIECES $shape")
        assertEquals("video/avc", shape.mime)
        assertEquals(90, shape.rotation)
        val times = frames(dst)
        assertTrue("${times.size} frames", kotlin.math.abs(times.size - 34 * 30) <= 2)
        val gaps = times.zipWithNext { x, y -> y - x }
        assertTrue("no frame is missing or doubled where two pieces meet: ${gaps.min()} to ${gaps.max()}", gaps.max() < 50_000 && gaps.min() > 20_000)
        assertTrue(isFaststart(dst))
        src.delete(); dst.delete(); work.deleteRecursively()
    }

    /**
     * "Optimize" must never make a file bigger.
     *
     * [MediaTargets.videoBitrate] is a target, not a ceiling on the source. A clip that is already
     * leaner than the target would otherwise be re-encoded UP to it — paying bytes AND a generation of
     * quality for the privilege. This was caught by measuring, not by reading the code: the rotation
     * fixture went in at 0.48 MB and came out at 0.59 MB.
     */
    @Test
    fun anAlreadyLeanClipIsNotInflatedByOptimizing() {
        val src = File(ctx.cacheDir, "lean-src.mp4")
        // 360p — small enough to be under the target on an encoder that does not follow the rate it
        // is asked for (the emulator's wrote 2.4 Mbps at 720p whether asked for 1.5 or 0.8).
        makeSourceVideo(src, 640, 360, frames = 60, srcBitrate = 500_000, rotation = 0)
        val before = shapeOf(src)
        log("LEAN BEFORE $before")
        assertTrue("fixture must actually be leaner than the target, was ${before.bitrate / 1000} kbps",
            before.bitrate < MediaTargets.videoBitrate(before.ms / 1000.0))

        val out = readVideoBytes(ctx, android.net.Uri.fromFile(src))!!
        val dst = File(ctx.cacheDir, "lean-out.mp4").apply { writeBytes(out) }
        val after = shapeOf(dst)
        log("LEAN AFTER  $after")
        log("LEAN ratio %.0f%% of original".format(100.0 * after.bytes / before.bytes))

        assertTrue("optimizing must not inflate: ${before.bytes} -> ${after.bytes} bytes",
            after.bytes <= before.bytes)
        assertTrue("and the clip must survive intact",
            kotlin.math.abs(before.ms - after.ms) < 500 && after.w > 0)
        src.delete(); dst.delete()
    }

    /** The finer look a paid sender chooses gets more than standard, and both keep to what a clip of this length may weigh. */
    @Test
    fun highQualityIsFinerAndBothKeepToTheirSize() {
        val src = File(ctx.cacheDir, "look-src.mp4")
        makeSourceVideo(src, 1920, 1080, frames = 120, srcBitrate = 20_000_000, rotation = 0)
        val made = VideoLook.entries.associateWith { look ->
            val dst = File(ctx.cacheDir, "look-$look.mp4").apply { writeBytes(readVideoBytes(ctx, android.net.Uri.fromFile(src), look = look)!!) }
            shapeOf(dst).also { log("LOOK $look  $it"); dst.delete() }
        }
        for ((look, s) in made) {
            assertEquals("video/avc", s.mime)
            assertTrue("$look ${s.bitrate}", s.bitrate <= MediaTargets.videoCeiling(s.ms / 1000.0, look) * 1.25)
        }
        assertTrue("$made", made.getValue(VideoLook.HIGH).bytes >= made.getValue(VideoLook.STANDARD).bytes)
        src.delete()
    }

    /**
     * The duration probe that gates the 15-minute refusal has to actually work on a real file.
     * The threshold itself is arithmetic; this proves the input to it is real, and that an ordinary
     * short clip is NOT refused (a cap that rejects everything would "pass" a naive test).
     */
    @Test
    fun theDurationProbeThatGatesTheCapReadsRealFiles() {
        val src = File(ctx.cacheDir, "dur-src.mp4")
        makeSourceVideo(src, 640, 480, frames = 60, srcBitrate = 2_000_000, rotation = 0)
        val seconds = shapeOf(src).ms / 1000.0
        log("duration probe read ${"%.2f".format(seconds)}s (cap ${MediaTargets.MAX_VIDEO_SECONDS}s)")
        assertTrue("probe must read a plausible duration, got $seconds", seconds > 1.0 && seconds < 10.0)
        assertTrue("a 2s clip must be far under the cap", seconds < MediaTargets.MAX_VIDEO_SECONDS)
        assertNotNull("and must therefore NOT be refused",
            readVideoBytes(ctx, android.net.Uri.fromFile(src)))
        src.delete()
    }
}

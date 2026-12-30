package com.blaineam.haven.core

/**
 * THE Android media compression targets — one place, so the three platforms can be compared at a
 * glance.
 *
 * Counterparts: Apple `MediaOptimizationTarget` + `VideoEncoder` (apple/HavenApp/), desktop
 * `MEDIA_TARGETS` (desktop/ui/app.js). The numbers below are deliberately IDENTICAL to Apple's;
 * where a platform genuinely cannot hit one, the divergence is named here rather than left to be
 * discovered from a file size.
 *
 * ## Why explicit numbers at all
 *
 * The old Android path computed its video bitrate as "≈4 bits/pixel, clamped to 2–8 Mbps". At
 * 1920×1080 that arithmetic is 1920*1080*4 = 8.3 Mbps, which clamps to the ceiling: **every
 * optimized 1080p clip was encoded at 8 Mbps**, nearly double Apple's target, and the "adaptive"
 * formula was in practice a constant stuck at its maximum. Apple had the same disease in a
 * different costume — `AVAssetExportSession` presets cap DIMENSIONS and then pick their own rate
 * (~8 Mbps at 1080p). Both were archival settings applied to something meant to cross a network,
 * and together they are why a real device was holding 53 items / 1.3 GB with single videos at
 * 320 MB.
 *
 * A bitrate is the only knob that actually targets a SIZE. Dimensions alone do not.
 *
 * ## Divergences from Apple, stated plainly
 *
 * - **Rotation is NOT baked into the pixels on Android.** Apple bakes it because `AVAssetWriter`
 *   emits a transform tag that some Android decode paths ignore, so a portrait iPhone clip arrived
 *   sideways. The reverse is not true: [android.media.MediaMuxer.setOrientationHint] writes the
 *   standard MP4 `tkhd` display matrix, which AVFoundation, ExoPlayer and Chrome all honour. Baking
 *   it here would mean replacing the decoder→encoder-surface path with an EGL/SurfaceTexture render
 *   pass (~250 lines) to fix a bug Android does not have. See the note in [MEDIA.md]; the cheap
 *   route if it is ever needed is `Mp4Composer.rotation()` from the mp4compose dependency this app
 *   already ships for story filters.
 * - **Audio inside a video is copied through, not re-encoded to 128 kbps.** Apple re-encodes. On
 *   Android the source track is virtually always already AAC from the camera, and re-encoding costs
 *   a second decode/encode pair plus a class of interleaving bug for a few hundred KB. Named here
 *   so it is a decision, not an oversight.
 */
object MediaTargets {

    // ---- Video ------------------------------------------------------------------------------
    /** Long edge of the encoded video. Short edge is [VIDEO_SHORT_EDGE]; aspect is preserved. */
    const val VIDEO_LONG_EDGE = 1920
    const val VIDEO_SHORT_EDGE = 1080

    /**
     * The most a clip may cost overall (video + audio + container), in bits per second. It depends on the LENGTH: what
     * matters is what a clip weighs, and one rate for all gave a ten-second clip of a thousand little lights as few bits
     * as fifteen minutes of someone talking, which is where the blocks came from (Dec 30, 2026).
     *
     * [VIDEO_RATE_SHORT] while the clip stays under [VIDEO_SHARE_BYTES], then as much as keeps it there, but never less
     * than [VIDEO_RATE_LONG]: at that rate the longest clip allowed (15 minutes) is 298 MB, under the 300 MB the owner
     * set. Same figures as Apple's `VideoEncoderTargets`.
     */
    fun videoCeiling(seconds: Double?): Int {
        if (seconds == null || !seconds.isFinite() || seconds <= 0.0) return VIDEO_RATE_LONG
        return (VIDEO_SHARE_BYTES * 8.0 / seconds).coerceIn(VIDEO_RATE_LONG.toDouble(), VIDEO_RATE_SHORT.toDouble()).toInt()
    }
    const val VIDEO_RATE_SHORT = 8_000_000
    const val VIDEO_RATE_LONG = 2_650_000
    const val VIDEO_SHARE_BYTES = 45_000_000

    /**
     * What the encoder is ASKED for: an EXPLICIT rate, with room under the ceiling for the sound and for an encoder that
     * runs over. `MediaCodec` averages towards it and some encoders land well over (measured: 3.96 Mbps out of a 2.4 Mbps
     * ask on the emulator's encoder), so the transcode measures what it produced and encodes again, asking for less,
     * until the result is under the ceiling.
     *
     * At most [VIDEO_BITRATE_MOST], where Apple goes up to the ceiling: Apple's encoder is told how good the picture should
     * look and spends less on a calm clip. Android phones have no such setting that can be relied on, and spend what they
     * are given.
     */
    fun videoBitrate(seconds: Double?): Int =
        ((videoCeiling(seconds) - VIDEO_AUDIO_BITRATE) / 1.05).toInt().coerceAtMost(VIDEO_BITRATE_MOST)
    const val VIDEO_BITRATE_MOST = 5_000_000

    /** Encodes one clip may take to get under [videoCeiling]: the first and two retries. */
    const val VIDEO_ENCODE_ATTEMPTS = 3

    /**
     * The last attempt's frame: 720p. Some encoders do not follow the rate they are asked for at
     * all (the emulator's produced the same bytes asked for 2.4, 1.5 and 1.0 Mbps); fewer pixels is
     * the one lever every encoder obeys. Apple's last attempt drops to 720p for the same reason.
     */
    const val VIDEO_LAST_RESORT_LONG_EDGE = 1280
    const val VIDEO_LAST_RESORT_SHORT_EDGE = 720

    /** A retry never asks the encoder for less than this; below it 1080p falls apart. */
    const val VIDEO_BITRATE_FLOOR = 600_000

    /** Never inflate a source that was already leaner than the target — see `transcodeVideo`. */
    const val VIDEO_I_FRAME_INTERVAL_SEC = 2
    const val VIDEO_FPS_DEFAULT = 30
    const val VIDEO_FPS_MIN = 1
    /** What a phone screen needs. 60 or 120 frames a second leave each one a half or a quarter of the bits. As on Apple. */
    const val VIDEO_FPS_MAX = 30

    /** Audio bitrate Apple uses for the track inside a video. See the divergence note above. */
    const val VIDEO_AUDIO_BITRATE = 128_000

    // ---- Stills -----------------------------------------------------------------------------
    /**
     * 1600px @ q62 (was 2048 @ q70). A feed photo, not an archive master.
     * `optimize` OFF keeps the old generous ceiling — that mode's entire promise is "as I shot it".
     */
    const val STILL_LONG_EDGE = 1600
    const val STILL_JPEG_QUALITY = 62
    const val STILL_LONG_EDGE_UNOPTIMIZED = 4096
    const val STILL_JPEG_QUALITY_UNOPTIMIZED = 95

    /** Rides the signed profile card to every circle member, so it stays small on purpose. */
    const val AVATAR_LONG_EDGE = 192
    const val AVATAR_JPEG_QUALITY = 70

    // ---- Standalone audio -------------------------------------------------------------------
    /**
     * Ceiling for an audio FILE shared in (WAV/AIFF/ALAC are uncompressed — tens of MB of speech).
     *
     * Android has no audio-file import path today: every `aud_` ref comes from the in-app recorder,
     * which already writes mono AAC at [VOICE_NOTE_BITRATE] — comfortably under this. The constant
     * exists so that when an import path lands it has a target to hit rather than inventing one.
     */
    const val STANDALONE_AUDIO_BITRATE = 96_000
    const val AUDIO_SAMPLE_RATE = 44_100
    /** Channel count is PRESERVED, capped at stereo — never upmix a mono voice note. */
    const val AUDIO_MAX_CHANNELS = 2

    /** The recorder is mono speech; 64k is already below the import ceiling, so it is not raised. */
    const val VOICE_NOTE_BITRATE = 64_000

    // ---- Limits -----------------------------------------------------------------------------
    /**
     * Longest video Haven will accept. Not a technical limit — a product one: without it a person
     * can hand their circle a feature film, and every member's device pays to store and move it.
     * Refused at IMPORT, before any ref is minted.
     */
    const val MAX_VIDEO_SECONDS = 15 * 60

    /** Attachment ceiling, applied AFTER transcode (a shrunk clip is checked at its final size). */
    const val MAX_VIDEO_BYTES = 60 * 1024 * 1024
}

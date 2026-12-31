package com.blaineam.haven.core

import android.content.Context
import android.net.Uri
import org.json.JSONObject

/**
 * The ONE implementation of "add a custom emoji", "attach a GIF", "react with a GIF" — the UI, the
 * keyboard paste handler and the QA driver all call these, so no path can skip sniffing, caps or
 * sealing. Blocking (decrypt/encode/seal): call off the main thread.
 */
object EmojiLibrary {
    /** What happened to the last GIF op, for the QA dump's `last_gif` / `last_op`. */
    @Volatile var lastGif: JSONObject = JSONObject().put("animated", false).put("bytes", 0).put("attached", false)
    @Volatile var lastOp: JSONObject = JSONObject()

    private fun info(bytes: ByteArray): ImageInfo? {
        runCatching { uniffi.haven_ffi.emojiSniffImage(bytes) }.getOrNull()?.let {
            return ImageInfo(it.format, it.w.toInt(), it.h.toInt(), it.animated)
        }
        return null
    }

    private fun recordOp(op: String, why: Reject?) {
        lastOp = JSONObject().put("op", op).apply { if (why != null) put("error", why.code) }
    }

    /** Add `:name:` to [circleId]'s set. Static images are shrunk to the caps; animated ones are refused when over. */
    fun addEmoji(circleId: String, name: String, raw: ByteArray): Ingest {
        val r = addEmojiInner(circleId, name, raw)
        recordOp("emoji_add", (r as? Ingest.Refused)?.why)
        return r
    }

    private fun addEmojiInner(circleId: String, name: String, raw: ByteArray): Ingest {
        val set = CircleEmojiStore.entries(circleId)
        IngestRules.checkNewName(name, set.map { it.name }, set.size)?.let { return Ingest.Refused(it) }
        var bytes = raw
        var meta = info(bytes)
        if (IngestRules.needsShrink(meta, bytes.size.toLong())) {
            bytes = EmojiImages.shrinkStill(bytes) ?: return Ingest.Refused(Reject.TOO_BIG)
            meta = info(bytes)
        }
        IngestRules.checkEmoji(meta, bytes.size.toLong())?.let { return Ingest.Refused(it) }
        meta!!
        val ref = LocalMedia.store(circleId, bytes)
        val ok = HavenNet.addEmoji(circleId, name, ref, meta.animated, meta.w, meta.h, bytes.size.toLong())
        return if (ok) Ingest.Ok(ref, meta.animated, bytes.size.toLong()) else Ingest.Refused(Reject.FAILED)
    }

    fun removeEmoji(circleId: String, name: String): Boolean {
        val ok = HavenNet.removeEmoji(circleId, name)
        recordOp("emoji_remove", if (ok) null else Reject.FAILED)
        return ok
    }

    /** Stage an image for a post / comment / reply / message: a GIF goes on moving, with fewer bytes (≤ 16 MB;
     *  [untouched]: exactly as it is); a still goes through the normal photo downscale. Returns the stored sealed ref.
     *  Not on main. */
    fun stageForAttachment(circleId: String, source: ByteArray, untouched: Boolean = false): Ingest {
        val meta = info(source)
        val raw = if (meta?.animated == true && !untouched) AnimatedPictures.ready(source) ?: source else source
        if (meta?.animated == true) {
            IngestRules.checkGif(meta, raw.size.toLong(), EmojiCaps.GIF_COMMENT_BYTES)?.let {
                lastGif = gifJson(true, raw.size, false); recordOp("gif_post", it); return Ingest.Refused(it)
            }
            val ref = LocalMedia.store(circleId, raw)
            lastGif = gifJson(true, raw.size, true); recordOp("gif_post", null)
            return Ingest.Ok(ref, true, raw.size.toLong())
        }
        if (meta == null) return Ingest.Refused(Reject.NOT_IMAGE)
        val jpeg = downscaleJpeg(raw, MediaTargets.STILL_LONG_EDGE, MediaTargets.STILL_JPEG_QUALITY)
            ?: return Ingest.Refused(Reject.FAILED)
        lastGif = gifJson(false, raw.size, true)
        return Ingest.Ok(LocalMedia.store(circleId, jpeg), false, jpeg.size.toLong())
    }

    /** Same, from a content Uri a keyboard / picker handed over. A little more than may be shared: it gets smaller. */
    fun stageFromUri(context: Context, circleId: String, uri: Uri): Ingest {
        val bytes = runCatching {
            context.contentResolver.openInputStream(uri)?.use { it.readNBytes((AnimatedPictures.SOURCE_BYTES + 1).toInt()) }
        }.getOrNull() ?: return Ingest.Refused(Reject.NOT_IMAGE)
        return stageForAttachment(circleId, bytes)
    }

    /** React to [postId] with an animated image of ≤ 2 MB (`gif:<ref>`). */
    fun reactWithGif(circleId: String, postId: String, raw: ByteArray): Ingest {
        val meta = info(raw)
        IngestRules.checkGif(meta, raw.size.toLong(), EmojiCaps.GIF_REACTION_BYTES)?.let {
            lastGif = gifJson(meta?.animated == true, raw.size, false); recordOp("gif_react", it); return Ingest.Refused(it)
        }
        val ref = LocalMedia.store(circleId, raw)
        HavenNet.reactGif(circleId, postId, ref)
        lastGif = gifJson(true, raw.size, true); recordOp("gif_react", null)
        return Ingest.Ok(ref, true, raw.size.toLong())
    }

    private fun gifJson(animated: Boolean, bytes: Int, attached: Boolean) =
        JSONObject().put("animated", animated).put("bytes", bytes).put("attached", attached)
}

/** Platform image work for emoji: shrink a still to the caps while keeping its alpha. */
object EmojiImages {
    fun shrinkStill(raw: ByteArray): ByteArray? = runCatching {
        val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeByteArray(raw, 0, raw.size, bounds)
        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / sample > EmojiCaps.EMOJI_EDGE_PX * 2) sample *= 2
        val src = android.graphics.BitmapFactory.decodeByteArray(raw, 0, raw.size,
            android.graphics.BitmapFactory.Options().apply { inSampleSize = sample }) ?: return null
        val scale = EmojiCaps.EMOJI_EDGE_PX.toFloat() / maxOf(src.width, src.height)
        val bmp = if (scale < 1f) android.graphics.Bitmap.createScaledBitmap(
            src, (src.width * scale).toInt().coerceAtLeast(1), (src.height * scale).toInt().coerceAtLeast(1), true) else src
        // PNG keeps alpha crisp; fall back to lossy WebP (alpha-preserving) until it fits the cap.
        var out = java.io.ByteArrayOutputStream().also { bmp.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        var q = 90
        while (out.size > EmojiCaps.EMOJI_STATIC_BYTES && q >= 30) {
            out = java.io.ByteArrayOutputStream().also {
                bmp.compress(android.graphics.Bitmap.CompressFormat.WEBP_LOSSY, q, it)
            }.toByteArray()
            q -= 15
        }
        out.takeIf { it.size <= EmojiCaps.EMOJI_STATIC_BYTES }
    }.getOrNull()
}

/** Settings → Motion (per device). */
object MotionPrefs {
    private lateinit var prefs: android.content.SharedPreferences
    private lateinit var appContext: Context
    val setting = androidx.compose.runtime.mutableStateOf(MotionSetting.AUTO)

    fun init(context: Context) {
        appContext = context.applicationContext
        prefs = appContext.getSharedPreferences("haven.motion", Context.MODE_PRIVATE)
        setting.value = MotionSetting.fromKey(prefs.getString("mode", null))
    }

    fun set(m: MotionSetting) {
        setting.value = m
        if (::prefs.isInitialized) prefs.edit().putString("mode", m.key).apply()
        AnimationHost.refreshMode()
    }

    /** The user's choice folded with Reduce Motion (animator scale 0), Battery Saver and Data Saver. */
    fun effective(): MotionSetting {
        if (!::appContext.isInitialized) return setting.value
        val reduce = runCatching {
            android.provider.Settings.Global.getFloat(appContext.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
        }.getOrDefault(false)
        val battery = runCatching {
            (appContext.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager).isPowerSaveMode
        }.getOrDefault(false)
        val data = runCatching {
            val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
            cm.restrictBackgroundStatus == android.net.ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED
        }.getOrDefault(false)
        return PlaybackScheduler.effective(setting.value, reduce, battery, data)
    }
}

/**
 * Per-device library of saved animated images ("Save to My GIFs"). Local files, app-private storage;
 * cross-device sync is a later step. Each file is named by its content hash, so saving twice is a no-op.
 */
class MyGifsLibrary(private val dir: java.io.File) {
    init { dir.mkdirs() }

    data class Item(val id: String, val file: java.io.File, val bytes: Long) {
        val reactionEligible: Boolean get() = bytes <= EmojiCaps.GIF_REACTION_BYTES
    }

    fun list(): List<Item> = (dir.listFiles { f -> f.isFile && f.name.endsWith(".gif.bin") } ?: emptyArray())
        .sortedByDescending { it.lastModified() }
        .map { Item(it.name.removeSuffix(".gif.bin"), it, it.length()) }

    /** Save [bytes] if they are an animated image within the 16 MB cap; returns the item, or why not. */
    fun save(bytes: ByteArray, animated: Boolean): Pair<Item?, Reject?> {
        if (!animated) return null to Reject.NOT_ANIMATED
        if (bytes.size > EmojiCaps.GIF_COMMENT_BYTES) return null to Reject.TOO_BIG
        val id = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).take(12).joinToString("") { "%02x".format(it) }
        val f = java.io.File(dir, "$id.gif.bin")
        if (!f.exists()) f.writeBytes(bytes) else f.setLastModified(System.currentTimeMillis())
        return Item(id, f, bytes.size.toLong()) to null
    }

    fun remove(id: String) { java.io.File(dir, "$id.gif.bin").delete() }
}

object MyGifs {
    private lateinit var lib: MyGifsLibrary
    val version = androidx.compose.runtime.mutableIntStateOf(0)
    fun init(context: Context) { lib = MyGifsLibrary(java.io.File(context.filesDir, "my-gifs")); version.intValue++ }
    fun list(): List<MyGifsLibrary.Item> = if (::lib.isInitialized) lib.list() else emptyList()
    fun save(bytes: ByteArray): Reject? {
        if (!::lib.isInitialized) return Reject.FAILED
        val animated = AnimatedRefs.detect(bytes)
        val (item, why) = lib.save(bytes, animated)
        if (item != null) version.intValue++
        return why
    }
    fun remove(id: String) { if (::lib.isInitialized) { lib.remove(id); version.intValue++ } }
}

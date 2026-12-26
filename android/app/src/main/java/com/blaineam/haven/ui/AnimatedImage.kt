package com.blaineam.haven.ui

import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import android.widget.ImageView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.blaineam.haven.R
import com.blaineam.haven.core.AnimatedBytes
import com.blaineam.haven.core.AnimatedRefs
import com.blaineam.haven.core.AnimatedSniff
import com.blaineam.haven.core.AnimationHost
import com.blaineam.haven.core.CircleEmojiEntry
import com.blaineam.haven.core.CircleEmojiStore
import com.blaineam.haven.core.EmojiTokens
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.LocalMedia
import com.blaineam.haven.core.MotionPrefs
import com.blaineam.haven.core.MotionSetting
import com.blaineam.haven.core.ReactionKind
import com.blaineam.haven.core.RelayEmojiPacks
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger

private val instanceSeq = AtomicInteger()

/** Decoded still frames (emoji posters, GIF-chip posters), shared so a long thread does not re-decode. */
private object PosterCache {
    private val lru = object : android.util.LruCache<String, ImageBitmap>(24 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ImageBitmap) = value.width * value.height * 4
    }
    fun get(k: String): ImageBitmap? = lru.get(k)
    fun put(k: String, v: ImageBitmap) { lru.put(k, v) }
}

/** First frame of an image's bytes, sampled down so its long edge is ≤ [maxEdge] px. */
internal fun decodePoster(bytes: ByteArray, maxEdge: Int): ImageBitmap? = runCatching {
    val b = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, b)
    var sample = 1
    while (maxOf(b.outWidth, b.outHeight) / sample > maxEdge * 2) sample *= 2
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })?.asImageBitmap()
}.getOrNull()

/** Bytes for a circle emoji entry: this circle's sealed media, or a relay pack's checked public image. */
internal suspend fun emojiBytes(circleId: String, e: CircleEmojiEntry): ByteArray? = withContext(Dispatchers.IO) {
    AnimatedBytes.get(e.contentRef)?.let { return@withContext it }
    val bytes = if (RelayEmojiPacks.isRelayEntry(e)) RelayEmojiPacks.imageBytes(e)
    else LocalMedia.load(circleId, e.contentRef) ?: run { HavenNet.requestMediaOnView(circleId, e.contentRef); null }
    bytes?.also { if (e.animated) AnimatedBytes.put(e.contentRef, it) }
}

private fun visibleFraction(b: androidx.compose.ui.geometry.Rect, w: Int, h: Int): Float =
    com.blaineam.haven.core.Visibility.fraction(b.left, b.top, b.right, b.bottom, w, h)

/**
 * The animated half of an image: reports its visibility to the shared [AnimationHost] and, while the
 * host says it is playing, draws the real animation OVER whatever poster is beneath it. At rest it
 * draws nothing but an optional ▶ (or GIF) badge and — when playback is tap-driven — catches the tap
 * that replays it. While playing it lets taps through (to the viewer). One instance = one id.
 * [tappable] false: the tap always belongs to the holder (a picker cell).
 */
@Composable
fun AnimatedLayer(
    key: Any,
    load: suspend () -> ByteArray?,
    modifier: Modifier,
    large: Boolean,
    contentScale: ContentScale = ContentScale.Fit,
    badge: Boolean = large,
    loopMsHint: Long = 0,
    tappable: Boolean = true,
) {
    val id = remember(key) { "a:${instanceSeq.incrementAndGet()}" }
    val view = LocalView.current
    var bytes by remember(key) { mutableStateOf<ByteArray?>(null) }
    val playing = id in AnimationHost.playingIds.value
    val mode = MotionPrefs.effective()
    DisposableEffect(id) { onDispose { AnimationHost.remove(id) } }
    // Bytes are fetched lazily — only when this image is about to play.
    LaunchedEffect(playing, key) { if (playing && bytes == null) bytes = load() }
    Box(
        modifier.onGloballyPositioned { c ->
            val root = view.rootView
            AnimationHost.report(id, visibleFraction(c.boundsInWindow(), root.width, root.height), large,
                loopMsHint.takeIf { it > 0 } ?: bytes?.let { AnimatedSniff.loopMillis(it) } ?: 0L)
        },
    ) {
        val b = bytes
        if (playing && b != null) {
            AndroidView(
                factory = { ctx -> ImageView(ctx).apply { scaleType = contentScale.toScaleType() } },
                update = { iv ->
                    if (iv.getTag(R.id.tag_animated_key) != id) {
                        iv.setTag(R.id.tag_animated_key, id)
                        try {
                            val d = ImageDecoder.decodeDrawable(ImageDecoder.createSource(ByteBuffer.wrap(b))) { dec, info, _ ->
                                var s = 1
                                while (maxOf(info.size.width, info.size.height) / s > 1080) s *= 2
                                if (s > 1) dec.setTargetSampleSize(s)
                            }
                            iv.setImageDrawable(d)
                            (d as? AnimatedImageDrawable)?.apply { repeatCount = AnimatedImageDrawable.REPEAT_INFINITE; start() }
                        } catch (_: Exception) { /* undecodable: the poster stays */ }
                    }
                },
                onRelease = { iv -> (iv.drawable as? AnimatedImageDrawable)?.stop(); iv.setImageDrawable(null) },
                modifier = Modifier.matchParentSizeCompat(),
            )
        } else if (mode != MotionSetting.NEVER) {
            if (tappable) Box(Modifier.matchParentSizeCompat().clickable { AnimationHost.tap(id) }
                .semantics { contentDescription = "play" })
            if (badge) PlayBadge(Modifier.align(Alignment.BottomStart))
        } else if (badge) {
            Text("GIF", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.Bold,
                modifier = Modifier.align(Alignment.BottomStart).padding(6.dp)
                    .background(Color.Black.copy(alpha = 0.55f), RoundedCornerShape(6.dp)).padding(horizontal = 5.dp, vertical = 2.dp))
        }
    }
}

private fun Modifier.matchParentSizeCompat(): Modifier = this.fillMaxSize()

private fun ContentScale.toScaleType(): ImageView.ScaleType = when (this) {
    ContentScale.Crop -> ImageView.ScaleType.CENTER_CROP
    ContentScale.FillBounds -> ImageView.ScaleType.FIT_XY
    else -> ImageView.ScaleType.FIT_CENTER
}

@Composable
private fun PlayBadge(modifier: Modifier) {
    Box(modifier.padding(6.dp).size(26.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.55f)),
        contentAlignment = Alignment.Center) {
        Text("▶", color = Color.White, fontSize = 11.sp)
    }
}

/** The overlay MediaImage lays over an animated GIF tile (poster is already drawn beneath it). */
@Composable
fun AnimatedMediaOverlay(circleId: String, ref: String, contentScale: ContentScale, modifier: Modifier) {
    AnimatedLayer(
        key = ref,
        load = {
            withContext(Dispatchers.IO) {
                AnimatedBytes.get(ref) ?: LocalMedia.load(circleId, ref)?.also { AnimatedBytes.put(ref, it) }
            }
        },
        modifier = modifier, large = true, contentScale = contentScale,
        loopMsHint = AnimatedRefs.loopMillis(ref),
    )
}

/** One custom emoji, [size] square: still → just the poster; animated → poster + the finite-play layer. */
@Composable
fun CustomEmojiGlyph(circleId: String, entry: CircleEmojiEntry, size: Dp, modifier: Modifier = Modifier, interactive: Boolean = true) {
    val density = androidx.compose.ui.platform.LocalDensity.current
    val px = with(density) { size.roundToPx() }.coerceAtLeast(16)
    val ck = "${entry.contentRef}@$px"
    var poster by remember(ck) { mutableStateOf(PosterCache.get(ck)) }
    LaunchedEffect(ck) {
        if (poster == null) {
            val b = emojiBytes(circleId, entry)
            if (b != null) {
                poster = withContext(Dispatchers.IO) { decodePoster(b, px) }?.also { PosterCache.put(ck, it) }
            }
        }
    }
    Box(modifier.size(size).semantics { contentDescription = ":${entry.name}:" }) {
        poster?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit) }
        if (entry.animated && interactive && poster != null) {
            AnimatedLayer(key = ck, load = { emojiBytes(circleId, entry) }, modifier = Modifier.fillMaxSize(),
                large = false, contentScale = ContentScale.Fit, badge = false)
        }
    }
}

/** A GIF reaction chip image: poster of a sealed media ref plus the finite-play layer. */
@Composable
fun GifChip(circleId: String, ref: String, height: Dp, modifier: Modifier = Modifier) {
    val density = androidx.compose.ui.platform.LocalDensity.current
    val px = with(density) { height.roundToPx() }.coerceAtLeast(32)
    val ck = "$ref@$px"
    var poster by remember(ck) { mutableStateOf(PosterCache.get(ck)) }
    LaunchedEffect(ck) {
        if (poster == null) {
            val b = withContext(Dispatchers.IO) {
                AnimatedBytes.get(ref) ?: LocalMedia.load(circleId, ref)?.also { AnimatedBytes.put(ref, it) }
                    ?: run { HavenNet.requestMediaOnView(circleId, ref); null }
            }
            if (b != null) poster = withContext(Dispatchers.IO) { decodePoster(b, px * 2) }?.also { PosterCache.put(ck, it) }
        }
    }
    val aspect = poster?.let { it.width.toFloat() / it.height.coerceAtLeast(1) } ?: 1f
    Box(modifier.height(height).aspectRatio(aspect.coerceIn(0.4f, 2.5f)).clip(RoundedCornerShape(6.dp))
        .semantics { contentDescription = "GIF" }) {
        poster?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
        if (poster != null) {
            AnimatedLayer(key = ck, load = { withContext(Dispatchers.IO) { AnimatedBytes.get(ref) ?: LocalMedia.load(circleId, ref) } },
                modifier = Modifier.fillMaxSize(), large = false, contentScale = ContentScale.Crop, badge = false)
        }
    }
}


/**
 * A reaction chip's label: a custom emoji or GIF draws as an image, anything else as text. Used by every
 * surface that shows `emoji count` (feed chips, comment chips, message chips, the reactions dialog).
 */
@Composable
fun ReactionLabel(circleId: String, emoji: String, count: Any?, fontSize: TextUnit, color: Color) {
    val suffix = count?.let { " $it" } ?: ""
    when (val k = EmojiTokens.parseReaction(emoji)) {
        is ReactionKind.Custom -> {
            val entry = CircleEmojiStore.resolve(circleId, k.name, k.ref8)
            if (entry == null) Text(":${k.name}:$suffix", color = color, fontSize = fontSize)
            else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                CustomEmojiGlyph(circleId, entry, 20.dp)
                if (suffix.isNotEmpty()) Text(suffix.trim(), color = color, fontSize = fontSize)
            }
        }
        is ReactionKind.Gif -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
            GifChip(circleId, k.contentRef, 28.dp)
            if (suffix.isNotEmpty()) Text(suffix.trim(), color = color, fontSize = fontSize)
        }
        // A friend's newer system has an emoji this one cannot draw: a quiet stand-in, never an empty box.
        else -> if (EmojiCatalog.canShow(emoji)) Text("$emoji$suffix", color = color, fontSize = fontSize)
        else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
            androidx.compose.foundation.Canvas(Modifier.size(16.dp).semantics { contentDescription = emoji }.testTag("reaction:undrawable")) {
                val w = 1.5.dp.toPx()
                drawCircle(color.copy(alpha = 0.6f), radius = (size.minDimension - w) / 2, style = androidx.compose.ui.graphics.drawscope.Stroke(w,
                    pathEffect = androidx.compose.ui.graphics.PathEffect.dashPathEffect(floatArrayOf(2.5.dp.toPx(), 2.dp.toPx()))))
            }
            if (suffix.isNotEmpty()) Text(suffix.trim(), color = color, fontSize = fontSize)
        }
    }
}

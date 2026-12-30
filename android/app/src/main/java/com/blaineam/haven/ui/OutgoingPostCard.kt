package com.blaineam.haven.ui

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyHorizontalGrid
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.BitmapSizing
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.LocalMedia
import com.blaineam.haven.core.LocationShare
import com.blaineam.haven.core.MediaProcessing
import com.blaineam.haven.core.MediaVariants
import com.blaineam.haven.core.OutgoingPost
import com.blaineam.haven.core.PendingAttachment
import com.blaineam.haven.core.PostOutbox
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** My post, in my own feed from the moment Post was tapped, while it is still being made ready. Apple parity. */
@Composable
fun OutgoingPostCard(post: OutgoingPost) {
    var askDiscard by remember { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(HavenTheme.card).padding(14.dp).testTag("outgoing:post"),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            HavenAvatar(runCatching { HavenNet.nodeIdHex }.getOrDefault(""), "", 40.dp, isMe = true)
            Text(stringResource(if (post.hold == null) R.string.posting_still_sending else R.string.posting_waiting_for_you),
                color = if (post.hold == null) HavenTheme.textPrimary else HavenTheme.pink, fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f).testTag("outgoing:status"))
            Box(Modifier.size(36.dp).clip(CircleShape).clickable { askDiscard = true }, contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.Close, stringResource(R.string.posting_discard), tint = HavenTheme.textSecondary, modifier = Modifier.size(18.dp))
            }
        }
        if (post.body.isNotBlank()) Text(post.body, color = HavenTheme.textPrimary, fontSize = 15.sp)
        val shown = MediaVariants.displayRefs(post.media).filterNot(LocationShare::isLocation)
        if (shown.isNotEmpty()) OutgoingGallery(post.targets.first().circleId, shown) {
            if (post.hold == null) ProgressStrip(stringResource(when {
                MediaProcessing.videoProgress != null -> R.string.posting_compressing
                shown.any(PendingAttachment::isPending) -> R.string.posting_preparing
                else -> R.string.posting_uploading
            }), MediaProcessing.videoProgress?.fraction)
        }
        when (post.hold) {
            null -> Text(stringResource(R.string.posting_can_leave), color = HavenTheme.textSecondary, fontSize = 11.sp)
            OutgoingPost.Hold.MISSING -> Question(R.string.posting_missing) {
                if (!post.isEmpty) TextButton({ PostOutbox.goOn(post.id) }, Modifier.testTag("outgoing:goOn")) {
                    Text(stringResource(R.string.posting_send_without), color = HavenTheme.pink)
                }
            }
            OutgoingPost.Hold.FULL_SIZE -> Question(R.string.posting_full_size) {
                TextButton({ PostOutbox.goOn(post.id) }) { Text(stringResource(R.string.posting_try_again), color = HavenTheme.pink) }
                TextButton({ PostOutbox.goOn(post.id, fullSize = true) }) { Text(stringResource(R.string.posting_send_full_size), color = HavenTheme.pink) }
            }
        }
    }
    if (askDiscard) AlertDialog(
        onDismissRequest = { askDiscard = false }, containerColor = HavenTheme.card,
        title = { Text(stringResource(R.string.posting_discard_title), color = HavenTheme.textPrimary) },
        confirmButton = { TextButton({ askDiscard = false; PostOutbox.discard(post.id) }) { Text(stringResource(R.string.posting_discard), color = HavenTheme.pink) } },
        dismissButton = { TextButton({ askDiscard = false }) { Text(stringResource(R.string.posting_keep_sending), color = HavenTheme.textSecondary) } },
    )
}

/**
 * Laid out as [MediaGallery] will show it once it is out, so nothing jumps: one fills the card in its own shape, two to ten
 * are pages, more are two rows. [strip] lies on the picture.
 */
@Composable
private fun OutgoingGallery(circleId: String, refs: List<String>, strip: @Composable () -> Unit) {
    val stills = refs.map { rememberStill(circleId, it, if (refs.size > 10) 360 else 1080) }
    if (refs.size > 10) {
        Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp))) {
            LazyHorizontalGrid(GridCells.Fixed(2), Modifier.fillMaxWidth().height(264.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                items(refs.size) { i -> Picture(stills[i], Modifier.size(129.dp).clip(RoundedCornerShape(12.dp)), ContentScale.Crop) }
            }
            Box(Modifier.align(Alignment.BottomCenter)) { strip() }
        }
        return
    }
    val aspect = carouselAspect(refs.mapIndexed { i, r -> stills[i]?.let { it.width.toFloat() / it.height } ?: rememberAspect(circleId, r) ?: DEFAULT_ASPECT })
    val cap = mediaMaxHeight()
    val pager = rememberPagerState { refs.size }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        Box(Modifier.fillMaxWidth().height(minOf(cap, maxWidth / aspect)).clip(RoundedCornerShape(16.dp)).testTag("outgoing:media")) {
            HorizontalPager(pager, Modifier.fillMaxSize()) { page ->
                Box(Modifier.fillMaxSize()) {
                    stills[page]?.let { MediaBackdrop(it, Modifier.matchParentSize()) }
                    Picture(stills[page], Modifier.fillMaxSize(), ContentScale.Fit)
                }
            }
            Column(Modifier.align(Alignment.BottomCenter), horizontalAlignment = Alignment.CenterHorizontally) {
                if (refs.size > 1) Row(Modifier.padding(bottom = 6.dp), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    repeat(refs.size) { i ->
                        Box(Modifier.size(6.dp).clip(CircleShape).background(Color.White.copy(alpha = if (i == pager.currentPage) 0.95f else 0.4f)))
                    }
                }
                strip()
            }
        }
    }
}

@Composable
private fun Picture(shot: ImageBitmap?, modifier: Modifier, scale: ContentScale) {
    if (shot != null) Image(shot, null, modifier, contentScale = scale)
    else Box(modifier.background(HavenTheme.textSecondary.copy(alpha = 0.15f)), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(Modifier.size(20.dp), color = HavenTheme.textSecondary, strokeWidth = 2.dp)
    }
}

/** What it looks like, from the picked file while that is made ready and from what came of it afterwards. */
@Composable
private fun rememberStill(circleId: String, ref: String, side: Int): ImageBitmap? {
    val still by produceState<ImageBitmap?>(null, ref, circleId) {
        // The copy lands a moment after the pick.
        for (i in 0 until 20) {
            value = withContext(Dispatchers.IO) {
                (if (PendingAttachment.isPending(ref)) PostOutbox.still(ref, side) else LocalMedia.displayBitmap(circleId, ref, side, side, BitmapSizing.Fit.FIT, cap = side))?.asImageBitmap()
            }
            if (value != null) break
            kotlinx.coroutines.delay(400)
        }
    }
    return still
}

/** How far it is, on the picture: the card stays the size of the post it becomes. White on a scrim, not a theme surface. */
@Composable
private fun ProgressStrip(line: String, fraction: Float?) {
    Column(Modifier.fillMaxWidth().background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.65f))))
        .padding(start = 14.dp, end = 14.dp, top = 28.dp, bottom = 12.dp).testTag("outgoing:progress"), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (fraction == null) CircularProgressIndicator(Modifier.size(14.dp), color = Color.White, strokeWidth = 2.dp)
            Text(line, color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, modifier = Modifier.weight(1f))
            if (fraction != null) Text(java.text.NumberFormat.getPercentInstance().format(fraction), color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        }
        if (fraction != null) LinearProgressIndicator(progress = { fraction }, modifier = Modifier.fillMaxWidth(), color = Color.White, trackColor = Color.White.copy(alpha = 0.3f))
    }
}

@Composable
private fun Question(text: Int, answers: @Composable () -> Unit) {
    Text(stringResource(text), color = HavenTheme.textSecondary, fontSize = 13.sp)
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) { answers() }
}

/** A picked photo or video that is still being made ready: its own picture, dimmed, so it is recognizable at once. */
@Composable
fun PendingTile(token: String, size: Dp, onRemove: (() -> Unit)? = null) {
    val failed = token in PostOutbox.failed
    // The copy lands a moment after the pick.
    val shot by produceState<Bitmap?>(null, token) {
        for (i in 0 until 20) {
            value = withContext(Dispatchers.IO) { PostOutbox.still(token) }
            if (value != null) break
            kotlinx.coroutines.delay(400)
        }
    }
    Box(Modifier.size(size).clip(RoundedCornerShape(12.dp)).background(HavenTheme.card), contentAlignment = Alignment.Center) {
        shot?.let { Image(it.asImageBitmap(), null, Modifier.matchParentSize(), contentScale = ContentScale.Crop) }
        Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.25f)))
        if (failed) Icon(Icons.Filled.ErrorOutline, stringResource(R.string.posting_full_size), tint = Color.White, modifier = Modifier.size(22.dp))
        else CircularProgressIndicator(Modifier.size(20.dp), color = Color.White, strokeWidth = 2.dp)
        if (onRemove != null) Text("✕", color = Color.White, fontSize = 13.sp,
            modifier = Modifier.align(Alignment.TopEnd).padding(3.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.6f))
                .clickable { onRemove() }.padding(horizontal = 6.dp, vertical = 1.dp))
    }
}

package com.blaineam.haven.ui

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.HavenNet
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
        if (shown.isNotEmpty()) LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            items(shown, key = { it }) { ref ->
                if (PendingAttachment.isPending(ref)) PendingTile(ref, 120.dp)
                else ComposerAttachmentTile(post.targets.first().circleId, ref, size = 120.dp)
            }
        }
        when (post.hold) {
            null -> {
                val video = MediaProcessing.videoProgress
                if (video != null) LinearProgressIndicator(progress = { video.fraction }, modifier = Modifier.fillMaxWidth(), color = HavenTheme.pink)
                Text(stringResource(R.string.posting_can_leave), color = HavenTheme.textSecondary, fontSize = 11.sp)
            }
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

package com.blaineam.haven.ui

import android.content.Context
import android.net.Uri
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.content.MediaType
import androidx.compose.foundation.content.ReceiveContentListener
import androidx.compose.foundation.content.TransferableContent
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.content.hasMediaType
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.core.AnimatedPictures
import com.blaineam.haven.core.CircleEmojiStore
import com.blaineam.haven.core.EmojiLibrary
import com.blaineam.haven.core.EmojiTokens
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.Ingest
import com.blaineam.haven.core.RelayEmojiPacks
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * `:par` in a composer → a strip of this circle's matching custom emoji; tapping one completes it to
 * `:party: `. The text is rewritten to the wire token (`:party#ref8:`) at send time, in HavenNet.
 */
@Composable
fun EmojiSuggestionStrip(circleId: String, draft: String, modifier: Modifier = Modifier, onDraft: (String) -> Unit) {
    if (!com.blaineam.haven.core.Entitlement.canSendCustomEmoji()) return   // completing a name is a custom-emoji send like the picker's
    val q = EmojiTokens.autocompleteQuery(draft, draft.length) ?: return
    HavenNet.feedVersion.value
    RelayEmojiPacks.version.intValue
    val hits = EmojiTokens.suggestions(CircleEmojiStore.all(circleId), q)
    if (hits.isEmpty()) return
    LazyRow(modifier.fillMaxWidth().padding(bottom = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        items(hits, key = { it.name }) { e ->
            Row(Modifier.clip(RoundedCornerShape(14.dp)).background(HavenTheme.card)
                .clickable { onDraft(EmojiTokens.applyCompletion(draft, draft.length, e.name).first) }
                .padding(horizontal = 8.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                CustomEmojiGlyph(circleId, e, 22.dp, interactive = false)
                Text(":${e.name}:", fontSize = 12.sp, color = HavenTheme.textPrimary, maxLines = 1)
            }
        }
    }
}

/**
 * Accept an image a system keyboard inserts (its GIF search, stickers) or the user pastes. The bytes
 * are read INSIDE the callback — a keyboard's content grant ends when it returns — then handed on.
 * A keyboard that pastes a link instead (no image data) is left alone: it stays a plain link, and
 * Haven never fetches it.
 */
@OptIn(ExperimentalFoundationApi::class)
fun Modifier.keyboardImageReceiver(context: Context, onImage: (ByteArray) -> Unit): Modifier =
    this.contentReceiver(object : ReceiveContentListener {
        override fun onReceive(transferableContent: TransferableContent): TransferableContent? {
            if (!transferableContent.hasMediaType(MediaType.Image)) return transferableContent
            val clip = transferableContent.clipEntry.clipData
            var consumed = false
            for (i in 0 until clip.itemCount) {
                val uri: Uri = clip.getItemAt(i).uri ?: continue
                val bytes = runCatching {
                    context.contentResolver.openInputStream(uri)?.use { it.readNBytes((AnimatedPictures.SOURCE_BYTES + 1).toInt()) }
                }.getOrNull() ?: continue
                onImage(bytes)
                consumed = true
            }
            return if (consumed) null else transferableContent
        }
    })

/**
 * The shared "an image arrived from a keyboard / paste" handler: stage it through [EmojiLibrary]
 * (the same path as the QA driver — sniff, 16 MB cap, seal) and hand the ref to [onRef]; a refusal
 * is told to the user, never swallowed.
 */
@Composable
fun rememberImageStager(circleId: String, onRef: (String) -> Unit): (ByteArray) -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    return remember(circleId) {
        { bytes: ByteArray ->
            scope.launch(Dispatchers.IO) {
                when (val r = EmojiLibrary.stageForAttachment(circleId, bytes)) {
                    is Ingest.Ok -> withContext(Dispatchers.Main) { onRef(r.ref) }
                    is Ingest.Refused -> withContext(Dispatchers.Main) {
                        android.widget.Toast.makeText(context,
                            if (r.why == com.blaineam.haven.core.Reject.TOO_BIG) com.blaineam.haven.R.string.gif_err_big else rejectMessage(r.why),
                            android.widget.Toast.LENGTH_LONG).show()
                    }
                }
            }
        }
    }
}

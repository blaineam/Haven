package com.blaineam.haven.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.HeldPostStore

/**
 * Under my own post while it waits: how far the upload has come, and why friends do not see it yet.
 * Renders nothing for a post that is not held. There is deliberately no "send now": friends must not
 * see a video they cannot play. Apple `HeldPostNotice` parity.
 */
@Composable
fun HeldPostNotice(eventId: String, modifier: Modifier = Modifier) {
    val post = HeldPostStore.items.firstOrNull { it.eventId == eventId } ?: return
    HeldPostStore.progressVersion.intValue   // recompose as upload windows land
    val done = HavenNet.heldUploadFraction(post)
    Column(modifier.fillMaxWidth().padding(top = 6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (done != null) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                LinearProgressIndicator(progress = { done.toFloat() }, modifier = Modifier.weight(1f), color = HavenTheme.pink)
                Text(percentText(done), color = HavenTheme.textSecondary, fontSize = 11.sp)
            }
        } else {
            CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp, color = HavenTheme.pink)
        }
        Text(stringResource(R.string.held_post_uploading), color = HavenTheme.textSecondary, fontSize = 11.sp)
    }
}

/** A whole percent in the user's locale, rounded down so it never says 100% early. */
internal fun percentText(fraction: Double): String =
    java.text.NumberFormat.getPercentInstance().format(kotlin.math.floor(fraction * 100 + 1e-6) / 100)

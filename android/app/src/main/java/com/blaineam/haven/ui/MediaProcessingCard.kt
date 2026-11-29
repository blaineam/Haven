package com.blaineam.haven.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.blaineam.haven.R
import androidx.compose.ui.unit.dp

/**
 * "Preparing your video…" — shown while [com.blaineam.haven.core.MediaProcessing] has work in flight.
 *
 * Renders NOTHING when idle, so it can be dropped into a composer unconditionally.
 *
 * The point is to distinguish slow from broken. Without it, a 35-second transcode and a silently
 * failed attach are the same experience: you tap, and nothing appears. That ambiguity was reported
 * on iOS as "attaching a video never attaches anything" when the attach was in fact working.
 */
@Composable
fun MediaProcessingCard(modifier: Modifier = Modifier) {
    val n = com.blaineam.haven.core.MediaProcessing.inFlight
    if (n <= 0) return
    Surface(
        modifier = modifier.fillMaxWidth().padding(vertical = 6.dp),
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surfaceVariant,
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            // Determinate once the video encoder has said how far it is.
            val video = com.blaineam.haven.core.MediaProcessing.videoProgress
            if (video != null) {
                CircularProgressIndicator(progress = { video.fraction }, modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
            } else {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
            }
            Text(
                // Plural only when it's actually plural — "Preparing 1 items" reads like a bug.
                if (n == 1) stringResource(R.string.mediaproc_one) else stringResource(R.string.mediaproc_many, n),
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.weight(1f, fill = false),
            )
            if (video != null) {
                // "45%", and "45% · 2×" while a clip that came out too big is encoded again.
                Text(
                    percentText(video.percent / 100.0) + if (video.pass > 1) " · ${video.pass}×" else "",
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
        }
    }
}

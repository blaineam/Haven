package com.blaineam.haven.ui

import android.content.Context
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.Limit

// Direct distribution: every limit is explained by Haven Plus. src/play has the same functions for the Google Play build,
// which never names a paid version (docs/PAID-TIER.md).

@Suppress("UNUSED_PARAMETER")
@Composable
fun LimitSheet(limit: Limit, onDismiss: () -> Unit) = PlusSheet(onDismiss)

@Composable
fun LockedEmojiGroup(name: String, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable { onClick() }
        .padding(top = 8.dp, bottom = 2.dp, start = 2.dp, end = 2.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.Lock, null, tint = HavenTheme.textSecondary, modifier = Modifier.size(14.dp))
        Text("  $name · " + stringResource(R.string.plus_badge), fontSize = 12.sp, color = HavenTheme.textSecondary)
    }
}

@Composable
fun VoiceCapNote(minutes: Int, onMore: () -> Unit) {
    Text(stringResource(R.string.plus_voice_limit, minutes), color = HavenTheme.textSecondary, fontSize = 12.sp)
    TextButton(onClick = onMore) { Text(stringResource(R.string.plus_learn_more), color = HavenTheme.pink) }
}

@Composable
fun PlusSettingsRow(onOpen: () -> Unit) {
    Column {
        Spacer(Modifier.height(8.dp))
        Text(stringResource(R.string.plus_settings_row), color = HavenTheme.pink, fontSize = 14.sp, fontWeight = FontWeight.Medium,
            modifier = Modifier.clip(RoundedCornerShape(8.dp)).clickable { onOpen() }.padding(vertical = 8.dp).testTag("plus:open"))
    }
}

@Composable
fun lockedPaletteName(name: String): String = stringResource(R.string.plus_locked_cd, name)

fun videoTooLongText(context: Context, maxSeconds: Int): String = context.getString(R.string.plus_video_limit, maxSeconds / 60)

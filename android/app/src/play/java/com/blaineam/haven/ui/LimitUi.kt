package com.blaineam.haven.ui

import android.content.Context
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.Limit

// Google Play distribution. This build is free and says nothing about any other: no limit is advertised, nothing is shown
// locked, and no word here hints at a version that can do more (owner decision 2026-12-27, docs/PAID-TIER.md). What cannot be
// used is left out of the screens; what a person can still run into gets one plain sentence that says what to do instead.
// Scripts/check-play-artifact.mjs scans the built bundle for the direct build's wording.

/** The sentence for a limit somebody can meet in this build; null for one whose control is not shown here at all. */
fun limitMessage(limit: Limit): Int? = when (limit) {
    Limit.POST_MEDIA -> R.string.limit_post_full
    Limit.CALL_SIZE -> R.string.limit_call_size
    Limit.VOICE_LENGTH -> R.string.limit_voice_stopped
    Limit.EMOJI, Limit.CUSTOM_EMOJI, Limit.GIF, Limit.PHOTO_QUALITY, Limit.SEND_ORIGINAL, Limit.PALETTE -> null
}

@Composable
fun LimitSheet(limit: Limit, onDismiss: () -> Unit) {
    val message = limitMessage(limit)
    if (message == null) { LaunchedEffect(limit) { onDismiss() }; return }
    AlertDialog(
        onDismissRequest = onDismiss, containerColor = HavenTheme.card,
        text = { Text(stringResource(message), color = HavenTheme.textPrimary, modifier = Modifier.testTag("limit:message")) },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_done), color = HavenTheme.pink) } },
    )
}

/** Never reached: Entitlement.showsLocked is false in this build, so no locked group is listed. */
@Suppress("UNUSED_PARAMETER")
@Composable
fun LockedEmojiGroup(name: String, onClick: () -> Unit) {}

@Suppress("UNUSED_PARAMETER")
@Composable
fun VoiceCapNote(minutes: Int, onMore: () -> Unit) {
    Text(stringResource(R.string.limit_voice_stopped), color = HavenTheme.textSecondary, fontSize = 12.sp)
}

@Suppress("UNUSED_PARAMETER")
@Composable
fun PlusSettingsRow(onOpen: () -> Unit) {}

@Composable
fun lockedPaletteName(name: String): String = name

@Suppress("UNUSED_PARAMETER")
fun videoTooLongText(context: Context, maxSeconds: Int): String = context.getString(R.string.limit_video_too_long)

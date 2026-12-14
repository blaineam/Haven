package com.blaineam.haven.ui

import android.provider.Settings
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.blaineam.haven.R
import com.blaineam.haven.core.Entitlement
import kotlinx.coroutines.delay

/** Plus's own accent: Haven's first two palette stops only (never the third, which can be amber). */
private fun plusBrush() = Brush.horizontalGradient(listOf(HavenTheme.stop1, HavenTheme.stop2))

private val PAID_PALETTES = listOf("ocean", "grape", "rose", "forest", "sky", "ember")
private val PAID_EMOJI = listOf("🦊", "🌮", "🚀", "🎸", "🪐", "🏔️")

private fun paletteColors(id: String): Pair<Color, Color> {
    val p = Palettes.byId(id)
    return Color(0xFF000000.toInt() or p.stop1) to Color(0xFF000000.toInt() or p.stop2)
}

/** True when the user turned animations off (Settings ▸ Accessibility ▸ Remove animations). */
@Composable
private fun reducedMotion(): Boolean {
    val ctx = LocalContext.current
    return remember {
        Settings.Global.getFloat(ctx.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    }
}

/**
 * The Haven Plus sheet on Android: a live hero (emoji, a recording bar growing from 3 to 15 minutes, the paid palettes),
 * a preview row per paid feature, the status, and the optional-support note (always shown). There is no purchase path in
 * the Play build; the direct build adds the licence-code box below the features.
 */
@Composable
fun PlusSheet(onDismiss: () -> Unit) {
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(
            color = HavenTheme.card,
            shape = RoundedCornerShape(28.dp),
            modifier = Modifier.padding(16.dp).widthIn(max = 560.dp).fillMaxWidth().heightIn(max = 760.dp),
        ) {
            Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp)) {
                PlusHero()
                Spacer(Modifier.height(16.dp))
                Text(stringResource(R.string.plus_headline), color = HavenTheme.textPrimary,
                    fontWeight = FontWeight.Bold, fontSize = 24.sp, modifier = Modifier.testTag("plus:title"))
                if (Entitlement.isPlus) {
                    Spacer(Modifier.height(8.dp))
                    Text(stringResource(R.string.plus_status_active), color = HavenTheme.pink,
                        fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                }
                Spacer(Modifier.height(14.dp))
                Text(stringResource(R.string.plus_paid_features_heading), color = HavenTheme.textPrimary,
                    fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                Spacer(Modifier.height(8.dp))
                FeatureRow(R.string.plus_feature_emoji) { EmojiPreview() }
                Spacer(Modifier.height(8.dp))
                // The 2026-12-13 rules apply only where Plus can be unlocked (direct build). The Play build must not advertise them.
                if (com.blaineam.haven.core.Entitlement.gated) {
                    FeatureRow(R.string.plus_feature_content) { EmojiPreview() }
                    Spacer(Modifier.height(8.dp))
                    FeatureRow(R.string.plus_feature_post_media) { MediaPreview() }
                    Spacer(Modifier.height(8.dp))
                    FeatureRow(R.string.plus_feature_quality) { MediaPreview() }
                    Spacer(Modifier.height(8.dp))
                    FeatureRow(R.string.plus_feature_calls) { PalettePreview() }
                    Spacer(Modifier.height(8.dp))
                }
                FeatureRow(R.string.plus_feature_media) { MediaPreview() }
                Spacer(Modifier.height(8.dp))
                FeatureRow(R.string.plus_feature_palettes) { PalettePreview() }
                Spacer(Modifier.height(14.dp))
                DirectUnlockSection()   // empty in the Play build
                Spacer(Modifier.height(8.dp))
                // Always shown on every paywall surface (docs/PAID-TIER.md).
                Text(stringResource(R.string.plus_support_note), color = HavenTheme.textSecondary, fontSize = 12.sp,
                    modifier = Modifier.testTag("plus:note"))
                Spacer(Modifier.height(8.dp))
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.End)) {
                    Text(stringResource(R.string.common_done), color = HavenTheme.pink)
                }
            }
        }
    }
}

@Composable
private fun FeatureRow(textRes: Int, preview: @Composable () -> Unit) {
    val big = LocalConfiguration.current.fontScale >= 1.5f
    val card = Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp))
        .background(HavenTheme.textPrimary.copy(alpha = 0.06f)).padding(14.dp)
    val text = @Composable {
        Text(stringResource(textRes), color = HavenTheme.textPrimary, fontSize = 14.sp)
    }
    if (big) {
        Column(card, verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Box(Modifier.width(96.dp).clearAndSetSemantics { }) { preview() }
            text()
        }
    } else {
        Row(card, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            Box(Modifier.width(96.dp).clearAndSetSemantics { }) { preview() }
            Box(Modifier.weight(1f)) { text() }
        }
    }
}

@Composable
private fun EmojiPreview() {
    Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) { PAID_EMOJI.take(4).forEach { Text(it, fontSize = 18.sp) } }
}

@Composable
private fun MediaPreview() {
    Box(Modifier.fillMaxWidth().height(8.dp).clip(CircleShape).background(HavenTheme.textPrimary.copy(alpha = 0.15f))) {
        Box(Modifier.fillMaxWidth().height(8.dp).clip(CircleShape).background(plusBrush()))
        Box(Modifier.padding(start = 19.dp).width(2.dp).height(8.dp).background(Color.White.copy(alpha = 0.85f)))
    }
}

@Composable
private fun PalettePreview() {
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        PAID_PALETTES.forEach { id ->
            val (a, b) = paletteColors(id)
            Box(Modifier.size(13.dp).clip(CircleShape).background(Brush.linearGradient(listOf(a, b))))
        }
    }
}

/** Live demo of the three things Plus adds. Still (a single settled frame) when animations are off. */
@Composable
private fun PlusHero() {
    val still = reducedMotion()
    var beat by remember { mutableIntStateOf(0) }
    LaunchedEffect(still) {
        if (still) return@LaunchedEffect
        while (true) { delay(1400); beat += 1 }
    }
    val scene = if (still) 0 else (beat / 3) % 3
    val (c1, c2) = paletteColors(PAID_PALETTES[beat % PAID_PALETTES.size])
    Box(
        Modifier.fillMaxWidth().heightIn(min = 150.dp).clip(RoundedCornerShape(24.dp))
            .background(Brush.linearGradient(listOf(c1.copy(alpha = 0.5f), c2.copy(alpha = 0.32f))))
            .border(1.dp, HavenTheme.textPrimary.copy(alpha = 0.10f), RoundedCornerShape(24.dp))
            .clearAndSetSemantics { },
        contentAlignment = Alignment.Center,
    ) {
        Crossfade(targetState = scene, animationSpec = tween(300), label = "plus-hero") { s ->
            Box(Modifier.padding(18.dp), contentAlignment = Alignment.Center) {
                when (s) {
                    0 -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        PAID_EMOJI.forEachIndexed { i, e ->
                            val lit = still || i <= beat % 6
                            val sc by animateFloatAsState(if (lit) 1f else 0.6f, tween(250), label = "emoji")
                            Box(Modifier.size(40.dp).scale(sc).alpha(if (lit) 1f else 0.35f).clip(CircleShape)
                                .background(Color.White.copy(alpha = 0.7f)), contentAlignment = Alignment.Center) {
                                Text(e, fontSize = 22.sp)
                            }
                        }
                    }
                    1 -> {
                        val long = still || beat % 2 == 1
                        val f by animateFloatAsState(if (long) 1f else 0.2f, tween(700), label = "media")
                        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text(if (long) "15:00" else "3:00", color = HavenTheme.textPrimary, fontSize = 40.sp, fontWeight = FontWeight.Bold)
                            Box(Modifier.fillMaxWidth().height(10.dp).clip(CircleShape).background(HavenTheme.textPrimary.copy(alpha = 0.12f))) {
                                Box(Modifier.fillMaxWidth(f).height(10.dp).clip(CircleShape).background(plusBrush()))
                            }
                        }
                    }
                    else -> Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        PAID_PALETTES.forEachIndexed { i, id ->
                            val (a, b) = paletteColors(id)
                            val on = i == beat % PAID_PALETTES.size
                            val sc by animateFloatAsState(if (on) 1.18f else 1f, tween(250), label = "dot")
                            Box(Modifier.size(34.dp).scale(sc).clip(CircleShape)
                                .background(Brush.linearGradient(listOf(a, b)))
                                .then(if (on) Modifier.border(3.dp, Color.White.copy(alpha = 0.9f), CircleShape) else Modifier))
                        }
                    }
                }
            }
        }
    }
}

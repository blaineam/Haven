package com.blaineam.haven.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.Entitlement

/**
 * The Haven Plus sheet on Android. There is no purchase path here: this build sells nothing (no Play Billing,
 * no web checkout). It shows what Plus adds, the status, and the optional-support note, which is always shown.
 */
@Composable
fun PlusSheet(onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = HavenTheme.card,
        title = { Text(stringResource(R.string.plus_title), color = HavenTheme.textPrimary) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                if (Entitlement.isPlus) {
                    Text(stringResource(if (Entitlement.isGrandfathered) R.string.plus_status_grandfathered else R.string.plus_status_active),
                        color = HavenTheme.pink, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                    Spacer(Modifier.height(8.dp))
                }
                Text(stringResource(R.string.plus_paid_features_heading), color = HavenTheme.textPrimary,
                    fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                Spacer(Modifier.height(4.dp))
                Text(stringResource(R.string.plus_feature_emoji), color = HavenTheme.textSecondary, fontSize = 13.sp)
                Text(stringResource(R.string.plus_feature_media), color = HavenTheme.textSecondary, fontSize = 13.sp)
                Text(stringResource(R.string.plus_feature_palettes), color = HavenTheme.textSecondary, fontSize = 13.sp)
                Spacer(Modifier.height(12.dp))
                DirectUnlockSection()   // empty in the Play build
                Spacer(Modifier.height(8.dp))
                // Always shown on every paywall surface (docs/PAID-TIER.md).
                Text(stringResource(R.string.plus_support_note), color = HavenTheme.textSecondary, fontSize = 12.sp,
                    modifier = Modifier.testTag("plus:note"))
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_done), color = HavenTheme.pink) }
        },
    )
}

package com.blaineam.haven.ui

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.Entitlement
import com.blaineam.haven.core.PlayBilling
import com.blaineam.haven.core.PlusPolicy

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

/**
 * The Haven Plus paywall. Optional by design: three products with store-localized prices from Play,
 * Restore purchases, and the optional-support note, which is always shown.
 */
@Composable
fun PlusSheet(onDismiss: () -> Unit) {
    val context = LocalContext.current
    LaunchedEffect(Unit) { PlayBilling.start(context) }
    val products = PlayBilling.products.value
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
                listOf(PlusPolicy.PRODUCT_MONTHLY to R.string.plus_monthly,
                    PlusPolicy.PRODUCT_YEARLY to R.string.plus_yearly,
                    PlusPolicy.PRODUCT_LIFETIME to R.string.plus_lifetime).forEach { (id, label) ->
                    val product = products.firstOrNull { it.id == id }
                    Row(
                        Modifier.fillMaxWidth().padding(vertical = 4.dp).clip(RoundedCornerShape(12.dp))
                            .clickable(enabled = product != null) {
                                context.findActivity()?.let { a -> product?.let { PlayBilling.purchase(a, it) } }
                            }
                            .padding(horizontal = 4.dp, vertical = 10.dp).testTag("plus:$id"),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(stringResource(label), color = HavenTheme.textPrimary, fontSize = 15.sp, modifier = Modifier.weight(1f))
                        Text(product?.price ?: stringResource(R.string.plus_price_unavailable),
                            color = if (product != null) HavenTheme.pink else HavenTheme.textSecondary,
                            fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
                TextButton(onClick = { PlayBilling.start(context); PlayBilling.refresh() },
                    modifier = Modifier.testTag("plus:restore")) {
                    Text(stringResource(R.string.plus_restore), color = HavenTheme.pink)
                }
                PlayBilling.message.value?.let {
                    Text(it, color = HavenTheme.textSecondary, fontSize = 12.sp)
                }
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

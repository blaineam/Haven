package com.blaineam.haven.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R

/**
 * Shown INSTEAD of the app when the saved identity cannot be unlocked (see `IdentityGate`). It never erases
 * on its own: "Try again" re-runs the open, and the destructive button sits apart and needs a second,
 * explicit confirmation that states the consequence.
 *
 * @param onTryAgain re-run the open; return true when it now works (the caller then relaunches normally).
 * @param onErase wipe the identity and restart; return false when the wipe failed (nothing was restarted).
 */
@Composable
fun IdentityRecoveryScreen(onTryAgain: () -> Boolean, onErase: () -> Boolean) {
    var retryFailed by remember { mutableStateOf(false) }
    var confirming by remember { mutableStateOf(false) }
    var eraseFailed by remember { mutableStateOf(false) }

    Column(
        Modifier.fillMaxSize().background(HavenTheme.background).safeDrawingPadding()
            .verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 24.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(Icons.Filled.Lock, contentDescription = null, tint = HavenTheme.pink, modifier = Modifier.size(44.dp))
        Spacer(Modifier.height(18.dp))
        Text(
            stringResource(R.string.identity_recovery_title),
            color = HavenTheme.textPrimary, fontSize = 22.sp, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center,
            modifier = Modifier.semantics { heading() }.testTag("recoveryTitle"),
        )
        Spacer(Modifier.height(12.dp))
        Text(
            stringResource(R.string.identity_recovery_body),
            color = HavenTheme.textSecondary, fontSize = 15.sp, textAlign = TextAlign.Center,
            modifier = Modifier.testTag("recoveryBody"),
        )
        if (retryFailed) {
            Spacer(Modifier.height(12.dp))
            Text(
                stringResource(R.string.identity_recovery_try_again_failed),
                color = HavenTheme.textPrimary, fontSize = 14.sp, textAlign = TextAlign.Center,
                modifier = Modifier.testTag("recoveryRetryFailed"),
            )
        }
        Spacer(Modifier.height(24.dp))
        BrandButton(stringResource(R.string.identity_recovery_try_again), Modifier.testTag("recoveryTryAgain")) {
            eraseFailed = false
            retryFailed = !onTryAgain()
        }
        // Clearly separate from the safe action, and never the default.
        Spacer(Modifier.height(36.dp))
        TextButton(onClick = { eraseFailed = false; confirming = true }, modifier = Modifier.testTag("recoveryErase")) {
            Text(stringResource(R.string.identity_recovery_erase), color = Color(0xFFF87171), fontWeight = FontWeight.SemiBold)
        }
        if (eraseFailed) {
            Spacer(Modifier.height(8.dp))
            Text(
                stringResource(R.string.identity_recovery_erase_failed),
                color = Color(0xFFF87171), fontSize = 14.sp, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().testTag("recoveryEraseFailed"),
            )
        }
    }

    if (confirming) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            containerColor = HavenTheme.card,
            title = { Text(stringResource(R.string.identity_recovery_erase_title), color = HavenTheme.textPrimary) },
            text = { Text(stringResource(R.string.identity_recovery_erase_body), color = HavenTheme.textSecondary) },
            confirmButton = {
                TextButton(onClick = {
                    confirming = false
                    eraseFailed = !onErase()
                }, modifier = Modifier.testTag("recoveryEraseConfirm")) {
                    Text(stringResource(R.string.identity_recovery_erase_confirm), color = Color(0xFFF87171))
                }
            },
            dismissButton = {
                TextButton(onClick = { confirming = false }, modifier = Modifier.testTag("recoveryEraseCancel")) {
                    Text(stringResource(R.string.common_cancel), color = HavenTheme.pink)
                }
            },
        )
    }
}

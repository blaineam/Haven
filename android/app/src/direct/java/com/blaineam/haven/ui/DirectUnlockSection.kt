package com.blaineam.haven.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.DirectUnlock
import com.blaineam.haven.core.Entitlement
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Direct distribution only: buying Plus on Stripe's page, and "enter your licence code", inside the Plus sheet. Hidden once Plus is active. */
@Composable
fun DirectUnlockSection() {
    if (Entitlement.isPlus) return
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<Int?>(null) }
    var waiting by remember { mutableStateOf(DirectUnlock.hasCheckout(context)) }
    fun show(out: DirectUnlock.Outcome) {
        message = when (out) {
            DirectUnlock.Outcome.ACTIVATED -> null
            DirectUnlock.Outcome.INVALID_CODE -> R.string.plus_code_invalid
            DirectUnlock.Outcome.NOT_ENTITLED -> R.string.plus_code_not_entitled
            DirectUnlock.Outcome.INSTALL_LIMIT -> R.string.plus_code_install_limit
            DirectUnlock.Outcome.OFFLINE -> R.string.plus_code_offline
            DirectUnlock.Outcome.REJECTED -> R.string.plus_code_rejected
            DirectUnlock.Outcome.PENDING -> R.string.plus_buy_pending
        }
    }
    fun buy(plan: DirectUnlock.Plan) {
        busy = true; message = null
        scope.launch {
            val page = withContext(Dispatchers.IO) { DirectUnlock.startCheckout(context, plan) }
            busy = false
            if (page == null) message = R.string.plus_buy_failed
            else { waiting = true; openExternal(context, page) }
        }
    }
    Column {
        Spacer(Modifier.height(8.dp))
        Text(stringResource(R.string.plus_buy_heading), color = HavenTheme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
        Row {
            TextButton(enabled = !busy, modifier = Modifier.testTag("plus:buy-yearly"), onClick = { buy(DirectUnlock.Plan.YEARLY) }) {
                Text(stringResource(R.string.plus_buy_yearly), color = HavenTheme.pink) }
            TextButton(enabled = !busy, modifier = Modifier.testTag("plus:buy-once"), onClick = { buy(DirectUnlock.Plan.ONCE) }) {
                Text(stringResource(R.string.plus_buy_once), color = HavenTheme.pink) }
        }
        Text(stringResource(R.string.plus_buy_note), color = HavenTheme.textSecondary, fontSize = 12.sp)
        if (waiting) TextButton(enabled = !busy, modifier = Modifier.testTag("plus:claim"), onClick = {
            busy = true; message = null
            scope.launch { val out = withContext(Dispatchers.IO) { DirectUnlock.claimCheckout(context) }; busy = false; show(out) }
        }) { Text(stringResource(R.string.plus_buy_claim), color = HavenTheme.pink) }
        Spacer(Modifier.height(12.dp))
        Text(stringResource(R.string.plus_code_heading), color = HavenTheme.textPrimary, fontSize = 14.sp)
        Spacer(Modifier.height(4.dp))
        Row {
            OutlinedTextField(value = code, onValueChange = { code = it.take(9) }, singleLine = true, enabled = !busy,
                label = { Text(stringResource(R.string.plus_code_label)) }, modifier = Modifier.testTag("plus:code"))
            Spacer(Modifier.width(8.dp))
            TextButton(enabled = !busy && code.isNotBlank(), modifier = Modifier.testTag("plus:activate"), onClick = {
                busy = true; message = null
                scope.launch {
                    val out = withContext(Dispatchers.IO) { DirectUnlock.activate(context, code) }
                    busy = false
                    show(out)
                }
            }) { Text(stringResource(R.string.plus_code_activate), color = HavenTheme.pink) }
        }
        message?.let { Text(stringResource(it), color = HavenTheme.textSecondary, fontSize = 12.sp, modifier = Modifier.testTag("plus:code-message")) }
    }
}

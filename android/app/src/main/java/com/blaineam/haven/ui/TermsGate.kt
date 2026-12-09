package com.blaineam.haven.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.TermsGateState
import com.blaineam.haven.core.TermsPolicy

/**
 * The terms gate (App Review 1.2 / Play UGC), parity with Apple TermsGateView and the desktop gate:
 * the same ground rules, one "I agree" button, nothing behind it until it is pressed. It is shown
 * to a new install before onboarding and again to everyone whenever [TermsPolicy.CURRENT_VERSION]
 * goes up. There is no dismiss, no skip and no other way in; Back leaves the app.
 */
@Composable
fun TermsGate(state: TermsGateState, content: @Composable () -> Unit) {
    if (state.accepted) content() else TermsGateScreen(onAgree = { state.accept() })
}

@Composable
fun TermsGateScreen(onAgree: () -> Unit) {
    Box(
        Modifier.fillMaxSize().background(HavenTheme.background).systemBarsPadding().testTag("termsGate"),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            Modifier.widthIn(max = 560.dp).fillMaxSize().padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Column(
                Modifier.weight(1f).verticalScroll(rememberScrollState()).testTag("termsScroll"),
                verticalArrangement = Arrangement.spacedBy(18.dp),
            ) {
                Text(
                    stringResource(R.string.terms_title),
                    modifier = Modifier.fillMaxWidth().semantics { heading() },
                    color = HavenTheme.textPrimary, fontWeight = FontWeight.Bold, fontSize = 28.sp,
                    textAlign = TextAlign.Center,
                )
                Text(stringResource(R.string.terms_intro), color = HavenTheme.textSecondary, fontSize = 14.sp)
                TermsRule("🚫", R.string.terms_never_t, R.string.terms_never_b)
                TermsRule("🛡️", R.string.terms_enforces_t, R.string.terms_enforces_b)
                TermsRule("📒", R.string.terms_report_t, R.string.terms_report_b)
                TermsRule("💜", R.string.terms_own_t, R.string.terms_own_b)
                TermsRule("🎂", R.string.terms_age_t, R.string.terms_age_b)
                TermsRule("📞", R.string.terms_calls_t, R.string.terms_calls_b)
                TermsRule("📄", R.string.terms_asis_t, R.string.terms_asis_b)
                Text(
                    stringResource(R.string.terms_agree_note),
                    modifier = Modifier.fillMaxWidth(),
                    color = HavenTheme.textSecondary, fontSize = 13.sp, textAlign = TextAlign.Center,
                )
                val context = LocalContext.current
                TermsLink(R.string.terms_read_full, "termsFullLink") { openInApp(context, TermsPolicy.FULL_TERMS_URL) }
                TermsLink(R.string.terms_privacy_link, "termsPrivacyLink") { openInApp(context, TermsPolicy.PRIVACY_URL) }
            }
            BrandButton(text = stringResource(R.string.terms_i_agree), modifier = Modifier.testTag("termsAgree")) { onAgree() }
        }
    }
}

@Composable
private fun TermsRule(icon: String, title: Int, body: Int) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(14.dp), verticalAlignment = Alignment.Top) {
        Text(icon, fontSize = 30.sp)
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(stringResource(title), color = HavenTheme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
            Text(stringResource(body), color = HavenTheme.textSecondary, fontSize = 14.sp)
        }
    }
}

@Composable
private fun TermsLink(label: Int, tag: String, onClick: () -> Unit) {
    Text(
        stringResource(label),
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(onClick = onClick).padding(vertical = 12.dp).testTag(tag),
        color = HavenTheme.pink, fontSize = 14.sp, fontWeight = FontWeight.Medium,
        textDecoration = TextDecoration.Underline, textAlign = TextAlign.Center,
    )
}

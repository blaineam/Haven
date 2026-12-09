package com.blaineam.haven.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.LicenseNotices
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Settings, About, Open source licenses: THIRD_PARTY_NOTICES.md, generated from the lockfiles by
 * Scripts/gen-third-party-notices.mjs and bundled as an asset (the same file as the repository root).
 */
@Composable
fun LicensesScreen() {
    val context = LocalContext.current
    val chunks by produceState(initialValue = emptyList<String>()) {
        value = withContext(Dispatchers.IO) {
            runCatching { context.assets.open(LicenseNotices.ASSET).bufferedReader().use { it.readText() } }
                .map { LicenseNotices.chunk(it, 40) }.getOrDefault(emptyList())
        }
    }
    Column(Modifier.fillMaxSize().padding(horizontal = 16.dp)) {
        Text(stringResource(R.string.licenses_intro), color = HavenTheme.textSecondary, fontSize = 13.sp, modifier = Modifier.padding(bottom = 12.dp))
        SelectionContainer {
            LazyColumn(Modifier.fillMaxWidth().testTag("licensesList")) {
                items(chunks) { chunk ->
                    Text(chunk, color = HavenTheme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 11.sp, lineHeight = 15.sp)
                }
            }
        }
    }
}

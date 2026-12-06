package com.blaineam.haven.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.MotionPrefs
import com.blaineam.haven.core.MotionSetting

/** Settings → Motion: how GIFs and animated emoji play on this device. */
@Composable
fun MotionSettingsCard() {
    val current = MotionPrefs.setting.value
    val options = listOf(
        MotionSetting.AUTO to R.string.motion_auto,
        MotionSetting.TAP to R.string.motion_tap,
        MotionSetting.NEVER to R.string.motion_never,
    )
    Column(Modifier.fillMaxWidth().havenCard().padding(16.dp)) {
        Text(stringResource(R.string.settings_motion_title), color = HavenTheme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 16.sp)
        Spacer(Modifier.height(4.dp))
        Text(stringResource(R.string.settings_motion_play), color = HavenTheme.textSecondary, fontSize = 13.sp)
        Spacer(Modifier.height(6.dp))
        Column(Modifier.selectableGroup()) {
            options.forEach { (m, label) ->
                Row(Modifier.fillMaxWidth().selectable(selected = current == m, role = Role.RadioButton) { MotionPrefs.set(m) }
                    .padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    RadioButton(selected = current == m, onClick = null,
                        colors = RadioButtonDefaults.colors(selectedColor = HavenTheme.pink))
                    Text(stringResource(label), color = HavenTheme.textPrimary, fontSize = 14.sp)
                }
            }
        }
        Spacer(Modifier.height(6.dp))
        Text(stringResource(R.string.motion_footer), color = HavenTheme.textSecondary, fontSize = 12.sp)
    }
}

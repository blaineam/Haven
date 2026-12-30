package com.blaineam.haven.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddAPhoto
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.PhotoNudge
import com.blaineam.haven.core.ProfileStore
import com.blaineam.haven.core.RelayNudge

/**
 * Suggests a profile photo at the top of the feed, in the relay nudge's look. Tapping it goes straight to the photo
 * picker and the crop. It waits its turn: with a request or the relay nudge showing, it stays away.
 */
@Composable
fun PhotoNudgeBanner(circleId: String) {
    val profile = ProfileStore.get(LocalContext.current)
    if (!PhotoNudge.state.isDue(profile.avatarB64.isNotBlank(), HavenNet.contacts.size, System.currentTimeMillis())) return

    // All four feed the relay nudge's own gate.
    val nudgeV by RelayNudge.version
    val relaysV by HavenNet.relaysVersion
    val hosting by HavenNet.hosting
    val circlesV by HavenNet.circlesVersion
    val relayNudge = remember(circleId, nudgeV, relaysV, hosting, circlesV) { RelayNudge.shouldShow(circleId) }
    // Tapped: whatever else turns up, stay until the picking is over, because the picker and the crop hang off this.
    var started by rememberSaveable { mutableStateOf(false) }
    if (!started && (relayNudge || HavenNet.pending.isNotEmpty())) return
    val photo = rememberAvatarPhoto {
        profile.setAvatar(it)
        HavenNet.syncWithContacts()   // re-share the updated business card, like Edit profile
    }

    // Everything in this banner is white-on-brand-gradient — never themed.
    Row(
        Modifier.fillMaxWidth()
            .background(HavenTheme.brandHorizontal, RoundedCornerShape(16.dp))
            .clickable { started = true; photo.pick() }
            .padding(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Filled.AddAPhoto, contentDescription = null, tint = Color.White, modifier = Modifier.size(24.dp))
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(stringResource(R.string.photo_nudge_title), color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(2.dp))
            Text(stringResource(R.string.photo_nudge_body), color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp)
        }
        Spacer(Modifier.width(8.dp))
        Box(
            Modifier.size(26.dp).clip(CircleShape)
                .background(Color.White.copy(alpha = 0.18f))
                .clickable { PhotoNudge.dismiss() },
            contentAlignment = Alignment.Center,
        ) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.nudge_dismiss), tint = Color.White, modifier = Modifier.size(15.dp)) }
    }
}

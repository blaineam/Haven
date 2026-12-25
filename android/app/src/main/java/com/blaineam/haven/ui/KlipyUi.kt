package com.blaineam.haven.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.KlipyGifs
import com.blaineam.haven.core.KlipyLink
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * The one-time "Load GIFs from Klipy?" consent (strings: docs/klipy-gifs.json). Accepting turns Klipy GIFs on
 * for this device; "Not now" leaves everything unloaded. Shown by a card tap, the search action and the
 * Settings switch, so nothing contacts Klipy before this is accepted.
 */
@Composable
fun KlipyConsentDialog(onAccept: () -> Unit, onDecline: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDecline,
        containerColor = HavenTheme.card,
        title = { Text(stringResource(R.string.klipy_consent_title), color = HavenTheme.textPrimary) },
        text = { Text(stringResource(R.string.klipy_consent_body), color = HavenTheme.textSecondary, fontSize = 14.sp,
            modifier = Modifier.testTag("klipy:consentBody")) },
        confirmButton = {
            TextButton(onClick = { KlipyGifs.setOn(true); onAccept() }, modifier = Modifier.testTag("klipy:accept")) {
                Text(stringResource(R.string.klipy_consent_accept), color = HavenTheme.pink)
            }
        },
        dismissButton = {
            TextButton(onClick = onDecline, modifier = Modifier.testTag("klipy:decline")) {
                Text(stringResource(R.string.klipy_consent_decline), color = HavenTheme.textSecondary)
            }
        },
    )
}

/**
 * A received Klipy link: a placeholder until the person taps it, then the GIF, fetched from Klipy straight
 * to memory (never disk) and played by the shared finite-play [AnimatedLayer]. Leaving the screen drops the
 * bytes, so the next view is a placeholder again — tap to load, every time. The first tap (or a tap while the
 * setting is off) asks for consent instead of loading.
 */
@Composable
fun KlipyCard(link: KlipyLink.Link, modifier: Modifier = Modifier) {
    var bytes by remember(link.url) { mutableStateOf<ByteArray?>(null) }
    var poster by remember(link.url) { mutableStateOf<ImageBitmap?>(null) }
    var loading by remember(link.url) { mutableStateOf(false) }
    var failed by remember(link.url) { mutableStateOf(false) }
    var askConsent by remember(link.url) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    fun load() {
        if (loading || !KlipyGifs.isOn) return
        loading = true; failed = false
        scope.launch {
            val b = withContext(Dispatchers.IO) { KlipyGifs.fetchMedia(link.url) }
            val p = b?.let { withContext(Dispatchers.IO) { decodePoster(it, 600) } }
            if (b == null || p == null) failed = true else { bytes = b; poster = p }
            loading = false
        }
    }
    // Turning the setting off puts a loaded card back to its placeholder.
    LaunchedEffect(KlipyGifs.isOn) { if (!KlipyGifs.isOn) { bytes = null; poster = null } }

    val shape = RoundedCornerShape(14.dp)
    val b = bytes
    val p = poster
    val card = modifier.widthIn(max = 240.dp).fillMaxWidth().aspectRatio(link.aspect).clip(shape).testTag("klipy:card")
    if (b != null && p != null) {
        Box(card.semantics { contentDescription = "GIF" }) {
            Image(p, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
            AnimatedLayer(key = link.url, load = { b }, modifier = Modifier.fillMaxSize(), large = true)
            // Klipy's mark on shared content (docs.klipy.com/attribution).
            Text(KlipyLink.WATERMARK, color = androidx.compose.ui.graphics.Color.White, fontSize = 10.sp, fontWeight = FontWeight.Bold,
                modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp)
                    .background(androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.45f), RoundedCornerShape(8.dp)).padding(horizontal = 6.dp, vertical = 2.dp))
        }
    } else {
        Box(
            card.background(HavenTheme.card).clickable {
                if (KlipyGifs.isOn) load() else askConsent = true
            },
            contentAlignment = Alignment.Center,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(8.dp)) {
                Text(stringResource(R.string.klipy_card_label), color = HavenTheme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                Text(
                    if (failed) stringResource(R.string.klipy_load_failed) else if (loading) "…" else stringResource(R.string.klipy_card_tap),
                    color = HavenTheme.textSecondary, fontSize = 12.sp,
                )
            }
        }
    }
    if (askConsent) {
        KlipyConsentDialog(
            onAccept = { askConsent = false; load() },
            onDecline = { askConsent = false },
        )
    }
}

/**
 * Settings: the "Klipy GIFs" switch and its footer. Turning it on goes through the consent dialog; off takes
 * effect at once (cards back to placeholders, search hidden).
 */
@Composable
fun KlipySettingsRow() {
    var askConsent by remember { mutableStateOf(false) }
    androidx.compose.foundation.layout.Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.klipy_settings_toggle), color = HavenTheme.textPrimary, fontSize = 14.sp, modifier = Modifier.weight(1f))
        androidx.compose.material3.Switch(
            checked = KlipyGifs.isOn,
            onCheckedChange = { if (it) askConsent = true else KlipyGifs.setOn(false) },
            modifier = Modifier.testTag("klipy:switch"),
            colors = androidx.compose.material3.SwitchDefaults.colors(checkedThumbColor = androidx.compose.ui.graphics.Color.White, checkedTrackColor = HavenTheme.pink),
        )
    }
    Text(stringResource(R.string.klipy_settings_footer), color = HavenTheme.textSecondary, fontSize = 12.sp)
    if (KlipyGifs.isOn && KlipyGifs.searchAvailable) Text(stringResource(R.string.klipy_settings_where), color = HavenTheme.textSecondary, fontSize = 12.sp,
        modifier = Modifier.padding(top = 4.dp).testTag("klipy:where"))
    if (askConsent) KlipyConsentDialog(onAccept = { askConsent = false }, onDecline = { askConsent = false })
}

/**
 * The composer's GIF search. Show it while [visible]: it asks for consent first (nothing is requested before),
 * then opens the sheet. [onPick] gets the whole message text to send (an allowlisted link plus `#w=&h=`).
 */
@Composable
fun KlipySearchEntry(visible: Boolean, onPick: (String) -> Unit, onDismiss: () -> Unit) {
    if (!visible) return
    if (!com.blaineam.haven.core.Entitlement.canSendGif()) { PlusSheet(onDismiss = onDismiss); return }
    if (!KlipyGifs.isOn) {
        KlipyConsentDialog(onAccept = {}, onDecline = onDismiss)
    } else {
        KlipyPickerSheet(onPick = { onPick(it); onDismiss() }, onDismiss = onDismiss)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun KlipyPickerSheet(onPick: (String) -> Unit, onDismiss: () -> Unit) {
    var query by remember { mutableStateOf("") }
    val items = remember { mutableStateListOf<KlipyLink.Item>() }
    var page by remember { mutableStateOf(1) }
    var hasNext by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    suspend fun fetch(q: String, pg: Int) {
        busy = true
        val res = withContext(Dispatchers.IO) { KlipyGifs.fetchPage(q, pg) }
        if (res == null) failed = true else {
            failed = false
            if (pg == 1) items.clear()
            items.addAll(res.items); page = pg; hasNext = res.hasNext
        }
        busy = false
    }
    // Trending when empty; otherwise search after the typing settles (the testing key allows 100 requests an hour).
    LaunchedEffect(query) {
        if (query.isNotEmpty()) delay(KlipyLink.SEARCH_DEBOUNCE_MS)
        fetch(query, 1)
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberBottomSheetState(initialValue = SheetValue.Hidden, enabledValues = setOf(SheetValue.Hidden, SheetValue.Expanded)),
        containerColor = HavenTheme.card,
    ) {
        Column(Modifier.fillMaxWidth().height(520.dp).padding(horizontal = 16.dp).padding(bottom = 16.dp).testTag("klipy:sheet")) {
            OutlinedTextField(
                value = query, onValueChange = { query = it }, singleLine = true,
                placeholder = { Text(KlipyLink.SEARCH_PLACEHOLDER) },
                modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(14.dp),
                colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink),
            )
            Spacer(Modifier.height(8.dp))
            if (failed) Text(stringResource(R.string.klipy_load_failed), color = HavenTheme.textSecondary, fontSize = 13.sp)
            LazyVerticalGrid(
                columns = GridCells.Fixed(2), modifier = Modifier.weight(1f).fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                itemsIndexed(items, key = { i, it -> "$i:${it.id}" }) { i, item ->
                    if (i >= items.size - 4 && hasNext && !busy) {
                        LaunchedEffect(page, items.size) { if (hasNext && !busy) fetch(query, page + 1) }
                    }
                    KlipyThumb(item, Modifier.clickable { onPick(item.sendText) })
                }
            }
            Text(KlipyLink.POWERED_BY, color = HavenTheme.textSecondary, fontSize = 11.sp,
                modifier = Modifier.fillMaxWidth().padding(top = 6.dp).testTag("klipy:powered"))
        }
    }
}

/** One result: fetched into memory only when it scrolls into view, moving for a moment (Settings ▸ Motion applies). */
@Composable
private fun KlipyThumb(item: KlipyLink.Item, modifier: Modifier) {
    val aspect = if (item.width != null && item.height != null) (item.width.toFloat() / item.height).coerceIn(0.5f, 2f) else 1f
    KlipyPreview(item.previewUrl, modifier.fillMaxWidth().aspectRatio(aspect)
        .testTag("klipy:result").semantics { contentDescription = "GIF" })
}

/** A Klipy preview. Its taps belong to whatever holds it: nothing here is tappable. */
@Composable
private fun KlipyPreview(url: String, modifier: Modifier) {
    var bytes by remember(url) { mutableStateOf<ByteArray?>(null) }
    var img by remember(url) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(url) {
        val b = withContext(Dispatchers.IO) { KlipyGifs.fetchMedia(url) } ?: return@LaunchedEffect
        img = withContext(Dispatchers.IO) { decodePoster(b, 300) }
        bytes = b
    }
    Box(modifier.clip(RoundedCornerShape(10.dp)).background(HavenTheme.background)) {
        img?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
        bytes?.let { b ->
            AnimatedLayer(key = url, load = { b }, modifier = Modifier.fillMaxSize(), large = false,
                contentScale = ContentScale.Crop, badge = false, tappable = false)
        }
    }
}

/** The picked GIF waiting above the post composer: what will be posted, and a way to take it back. */
@Composable
fun KlipyStagedGif(message: String, modifier: Modifier = Modifier, onRemove: () -> Unit) {
    val link = KlipyLink.parse(message) ?: return
    androidx.compose.foundation.layout.Row(modifier.fillMaxWidth().testTag("klipy:staged"), verticalAlignment = Alignment.CenterVertically) {
        KlipyPreview(link.url, Modifier.height(72.dp).aspectRatio(link.aspect.coerceIn(0.5f, 2f)))
        Text(stringResource(R.string.klipy_card_label), color = HavenTheme.textSecondary, fontSize = 12.sp,
            modifier = Modifier.weight(1f).padding(horizontal = 10.dp))
        Text("✕", color = HavenTheme.textSecondary, fontSize = 16.sp,
            modifier = Modifier.testTag("klipy:unstage").clickable(onClick = onRemove).padding(8.dp))
    }
}

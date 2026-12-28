package com.blaineam.haven.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.Ingest
import com.blaineam.haven.core.KlipyGifs
import com.blaineam.haven.core.KlipyLink
import com.blaineam.haven.core.Reject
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
 * The size of a Klipy card and of the GIF that replaces it, so nothing moves when it loads: the GIF's own shape
 * inside [max] by [max], never smaller than the words on the placeholder need. All in pixels.
 */
internal fun klipyBoxSize(aspect: Float, available: Int, max: Int, minWidth: Int, minHeight: Int): Pair<Int, Int> {
    val widest = minOf(available, max).coerceAtLeast(1)
    val r = if (aspect.isFinite() && aspect > 0f) aspect else 16f / 9f
    val height = minOf(widest / r, max.toFloat())
    return Pair((height * r).toInt().coerceIn(minOf(minWidth, widest), widest), height.toInt().coerceAtLeast(minHeight))
}

private fun Modifier.klipyBox(aspect: Float) = layout { measurable, c ->
    val max = 320.dp.roundToPx()
    val (w, h) = klipyBoxSize(aspect, if (c.hasBoundedWidth) c.maxWidth else max, max, 150.dp.roundToPx(), 72.dp.roundToPx())
    val p = measurable.measure(androidx.compose.ui.unit.Constraints.fixed(w, h))
    layout(w, h) { p.place(0, 0) }
}

/**
 * A Klipy link in a post, comment or message: a placeholder, then the GIF, fetched from Klipy straight to memory
 * (never disk) and played by the shared finite-play [AnimatedLayer]. Once Klipy is accepted it loads as it comes on
 * screen while Settings ▸ Motion plays GIFs automatically, and otherwise when it is tapped. A tap while the setting
 * is off asks for consent instead of loading.
 */
@Composable
fun KlipyCard(link: KlipyLink.Link, modifier: Modifier = Modifier) {
    var bytes by remember(link.url) { mutableStateOf<ByteArray?>(null) }
    var poster by remember(link.url) { mutableStateOf<ImageBitmap?>(null) }
    var loading by remember(link.url) { mutableStateOf(false) }
    var failed by remember(link.url) { mutableStateOf(false) }
    var askConsent by remember(link.url) { mutableStateOf(false) }
    var onScreen by remember(link.url) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val loadsItself = KlipyGifs.loadsItself

    fun load() {
        if (loading || !KlipyGifs.isOn) return
        loading = true; failed = false
        scope.launch {
            val b = withContext(Dispatchers.IO) { KlipyGifs.fetchMedia(link.url) }
            val p = b?.let { withContext(Dispatchers.IO) { decodePoster(it, 600) } }
            if (b == null || p == null) failed = true else if (KlipyGifs.isOn) { bytes = b; poster = p }
            loading = false
        }
    }
    // Turning the setting off puts a loaded card back to its placeholder.
    LaunchedEffect(KlipyGifs.isOn) { if (!KlipyGifs.isOn) { bytes = null; poster = null; failed = false } }
    // Runs again when a setting changes, so the GIFs already in a conversation follow it.
    LaunchedEffect(loadsItself, onScreen) { if (loadsItself && onScreen && bytes == null && !failed) load() }

    val b = bytes
    val p = poster
    val card = modifier.klipyBox(link.aspect).clip(RoundedCornerShape(14.dp)).testTag("klipy:card")
        .onGloballyPositioned { onScreen = it.isAttached && !it.boundsInWindow().isEmpty }
    if (b != null && p != null) {
        Box(card.semantics { contentDescription = "GIF" }) {
            Image(p, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
            AnimatedLayer(key = link.url, load = { b }, modifier = Modifier.fillMaxSize(), large = true)
        }
    } else {
        BoxWithConstraints(
            card.background(HavenTheme.card).clickable {
                if (KlipyGifs.isOn) load() else askConsent = true
            },
            contentAlignment = Alignment.Center,
        ) {
            val roomy = maxHeight >= 120.dp
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(12.dp)) {
                if (roomy) {
                    androidx.compose.material3.Icon(androidx.compose.material.icons.Icons.Filled.PlayArrow, null,
                        tint = HavenTheme.textSecondary, modifier = Modifier.size(28.dp))
                    Spacer(Modifier.height(6.dp))
                }
                Text(stringResource(if (failed) R.string.klipy_load_failed else R.string.klipy_card_label), color = HavenTheme.textPrimary,
                    fontSize = 14.sp, lineHeight = 18.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (!failed && (loading || !loadsItself)) Text(if (loading) "…" else stringResource(R.string.klipy_card_tap),
                    color = HavenTheme.textSecondary, fontSize = 12.sp, lineHeight = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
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
    if (KlipyGifs.isOn && com.blaineam.haven.core.Entitlement.offersGifSearch) Text(stringResource(R.string.klipy_settings_where), color = HavenTheme.textSecondary, fontSize = 12.sp,
        modifier = Modifier.padding(top = 4.dp).testTag("klipy:where"))
    if (askConsent) KlipyConsentDialog(onAccept = { askConsent = false }, onDecline = { askConsent = false })
}

/**
 * The composer's GIF search. Show it while [visible]: it asks for consent first (nothing is requested before),
 * then opens the sheet. [onRef] gets the picked GIF as an attachment already stored for [circleId], like one from My GIFs.
 */
@Composable
fun KlipySearchEntry(visible: Boolean, circleId: String, onRef: (String) -> Unit, onDismiss: () -> Unit) {
    if (!visible) return
    if (!com.blaineam.haven.core.Entitlement.canSendGif()) { LimitSheet(com.blaineam.haven.core.Limit.GIF, onDismiss = onDismiss); return }
    if (!KlipyGifs.isOn) {
        KlipyConsentDialog(onAccept = {}, onDecline = onDismiss)
    } else {
        KlipyPickerSheet(circleId, onRef = { onRef(it); onDismiss() }, onDismiss = onDismiss)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun KlipyPickerSheet(circleId: String, onRef: (String) -> Unit, onDismiss: () -> Unit) {
    var query by remember { mutableStateOf("") }
    val items = remember { mutableStateListOf<KlipyLink.Item>() }
    var page by remember { mutableStateOf(1) }
    var hasNext by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var picking by remember { mutableStateOf<KlipyLink.Item?>(null) }   // the result being loaded and attached
    var pickError by remember { mutableStateOf<Int?>(null) }
    val scope = rememberCoroutineScope()

    fun pick(item: KlipyLink.Item) {
        if (picking != null) return
        picking = item; pickError = null
        scope.launch {   // closing the sheet ends this, and nothing is attached
            val r = withContext(Dispatchers.IO) { KlipyGifs.attach(circleId, item) }
            picking = null
            when (r) {
                is Ingest.Ok -> onRef(r.ref)
                is Ingest.Refused -> pickError = if (r.why == Reject.TOO_BIG) R.string.gif_err_big else R.string.klipy_load_failed
            }
        }
    }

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
                modifier = Modifier.fillMaxWidth(), shape = CircleShape,
                colors = searchPillColors(),
            )
            Spacer(Modifier.height(8.dp))
            (pickError ?: R.string.klipy_load_failed.takeIf { failed })?.let {
                Text(stringResource(it), color = HavenTheme.textSecondary, fontSize = 13.sp, modifier = Modifier.testTag("klipy:error"))
            }
            LazyVerticalGrid(
                columns = GridCells.Fixed(2), modifier = Modifier.weight(1f).fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                itemsIndexed(items, key = { i, it -> "$i:${it.id}" }) { i, item ->
                    if (i >= items.size - 4 && hasNext && !busy) {
                        LaunchedEffect(page, items.size) { if (hasNext && !busy) fetch(query, page + 1) }
                    }
                    Box(contentAlignment = Alignment.Center) {
                        KlipyThumb(item, Modifier.clickable { pick(item) })
                        if (picking === item) androidx.compose.material3.CircularProgressIndicator(Modifier.size(28.dp).testTag("klipy:picking"), color = HavenTheme.pink)
                    }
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

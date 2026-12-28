package com.blaineam.haven.ui

import com.blaineam.haven.core.Entitlement
import android.graphics.Paint
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import com.blaineam.haven.R
import com.blaineam.haven.core.CircleEmojiEntry
import com.blaineam.haven.core.CircleEmojiStore
import com.blaineam.haven.core.EmojiCaps
import com.blaineam.haven.core.EmojiLibrary
import com.blaineam.haven.core.EmojiNames
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.Ingest
import com.blaineam.haven.core.MyGifs
import com.blaineam.haven.core.RelayEmojiPacks
import com.blaineam.haven.core.Reject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A sheet's search field: a filled capsule, like the composer's message box. */
@Composable
internal fun searchPillColors() = OutlinedTextFieldDefaults.colors(
    focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink,
    unfocusedBorderColor = HavenTheme.textPrimary.copy(alpha = 0.16f),
    focusedContainerColor = HavenTheme.textPrimary.copy(alpha = 0.08f),
    unfocusedContainerColor = HavenTheme.textPrimary.copy(alpha = 0.08f),
)

/** One pickable emoji: base glyph, search name, and skin-tone / gender variants. */
data class EmojiItem(val glyph: String, val name: String, val variants: List<String>)

/**
 * Every emoji Unicode defines (generated [EmojiData]) minus any this device cannot draw yet, so a
 * fresh Unicode release never shows as an empty box on an older Android. minSdk 29 draws up to
 * Emoji 12.0; anything newer is probed against the system fonts.
 */
object EmojiCatalog {
    const val ALWAYS_DRAWABLE = 12.0
    private val paint by lazy { Paint() }

    private fun deviceCanDraw(s: String, version: Double) = version <= ALWAYS_DRAWABLE || paint.hasGlyph(s)

    private val shown = java.util.concurrent.ConcurrentHashMap<String, Boolean>()

    /**
     * Whether an emoji that did not come from [groups] (a friend's reaction from a newer system, one typed in, a skin
     * tone added to an older emoji later) can be drawn here. Only code points from the blocks still being filled are
     * probed, one by one: everything older every supported Android draws, and a sequence of known ones is at worst drawn
     * as its parts. [sequences] asks for the whole sequence as one picture, for something offered to pick.
     */
    fun canShow(s: String, sequences: Boolean = false): Boolean {
        fun drawn(g: String) = shown.getOrPut(g) { paint.hasGlyph(g) }
        if (sequences) return drawn(s)
        return s.codePoints().allMatch { (it !in 0x1FA70..0x1FAFF && it !in 0x1F6D5..0x1F6DF && it !in 0x1F900..0x1F9FF) || drawn(String(Character.toChars(it))) }
    }

    /** [s] for a line of text: an emoji this device cannot draw is its name. */
    fun words(s: String): String = if (canShow(s)) s
        else EmojiData.groups.firstNotNullOfOrNull { (_, e) -> e.firstOrNull { it.size > 2 && (it[0] == s || it.indexOf(s) > 2) }?.get(1) } ?: "◌"

    /** Fold the raw generated data into pickable groups, keeping only what [canDraw] allows. */
    fun build(
        data: List<Pair<String, List<List<String>>>>,
        canDraw: (glyph: String, version: Double) -> Boolean,
    ): List<Pair<String, List<EmojiItem>>> = data.mapNotNull { (name, entries) ->
        val items = entries.mapNotNull { f ->
            if (f.size < 3) return@mapNotNull null
            val ver = f[2].toDoubleOrNull() ?: 0.0
            if (!canDraw(f[0], ver)) null
            else EmojiItem(f[0], f[1], f.drop(3).filter { canDraw(it, ver) })
        }
        if (items.isEmpty()) null else name to items
    }

    val groups: List<Pair<String, List<EmojiItem>>> by lazy { build(EmojiData.groups, ::deviceCanDraw) }

    fun search(q: String, from: List<Pair<String, List<EmojiItem>>> = groups): List<EmojiItem> {
        val needle = q.trim().lowercase()
        if (needle.isEmpty()) return emptyList()
        return from.flatMap { it.second }.filter { it.name.contains(needle) || it.glyph == needle }
    }
}

/**
 * The reaction picker: your quick row, a search box, then the whole Unicode set in a scrolling
 * grid. Long-press an emoji with skin-tone / gender variants to choose one.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun UnicodeEmojiPanel(quick: List<String>, onPick: (String) -> Unit, modifier: Modifier = Modifier) {
    var query by remember { mutableStateOf("") }
    // The tier gates PICKING only: groups beyond the free two show locked in the direct build, and are left out of the Play build.
    // Typing or pasting any emoji, and everything received, is never gated.
    val tier = com.blaineam.haven.core.Entitlement.tier
    var showLimit by remember { mutableStateOf(false) }
    if (showLimit) LimitSheet(com.blaineam.haven.core.Limit.EMOJI, onDismiss = { showLimit = false })
    Column(modifier) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            quick.forEach { e ->
                Box(Modifier.clip(CircleShape).clickable { onPick(e) }.padding(6.dp)) { Text(e, fontSize = 22.sp) }
            }
        }
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            placeholder = { Text(stringResource(R.string.circle_any_emoji_placeholder), fontSize = 13.sp) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
            shape = CircleShape,
            colors = searchPillColors(),
        )
        val searching = query.isNotBlank()
        val hits = remember(query, tier) {
            EmojiCatalog.search(query, EmojiCatalog.groups.filter { com.blaineam.haven.core.PlusPolicy.canUseEmojiGroup(it.first, tier) })
        }
        // A glyph typed or pasted into the box that is not in the catalog (a future emoji, a
        // keyboard sticker) is still offered as-is — the old free-text behaviour.
        val literal = query.trim().takeIf { searching && hits.isEmpty() && it.any { c -> !c.isLetterOrDigit() } && EmojiCatalog.canShow(it) }
        LazyVerticalGrid(
            columns = GridCells.Adaptive(44.dp),
            modifier = Modifier.fillMaxWidth().height(260.dp),
            horizontalArrangement = Arrangement.Center,
        ) {
            if (!searching) {
                EmojiCatalog.groups.forEach { (name, items) ->
                    if (!com.blaineam.haven.core.PlusPolicy.canUseEmojiGroup(name, tier)) {
                        if (Entitlement.showsLocked) item(span = { GridItemSpan(maxLineSpan) }, key = "h:$name") {
                            LockedEmojiGroup(name, onClick = { showLimit = true })
                        }
                        return@forEach
                    }
                    item(span = { GridItemSpan(maxLineSpan) }, key = "h:$name") {
                        Text(name, fontSize = 12.sp, color = HavenTheme.textSecondary,
                            modifier = Modifier.padding(top = 8.dp, bottom = 2.dp))
                    }
                    items(items, key = { "$name:${it.glyph}" }) { EmojiCell(it, onPick) }
                }
            } else if (literal != null) {
                item { EmojiCell(EmojiItem(literal, literal, emptyList()), onPick) }
            } else {
                items(hits, key = { it.glyph }) { EmojiCell(it, onPick) }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun EmojiCell(item: EmojiItem, onPick: (String) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Box(
        Modifier.clip(CircleShape).combinedClickable(
            onClick = { onPick(item.glyph) },
            onLongClick = { if (item.variants.isNotEmpty()) menu = true },
        ).padding(6.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(item.glyph, fontSize = 24.sp)
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            val variants = remember(item) { item.variants.filter { EmojiCatalog.canShow(it, sequences = true) } }
            variants.forEach { v ->
                DropdownMenuItem(text = { Text(v, fontSize = 24.sp) }, onClick = { menu = false; onPick(v) })
            }
        }
    }
}


/**
 * The reaction picker. With a [circleId] it grows two more tabs next to the Unicode one:
 *  - **Custom** — this circle's emoji (anyone adds; long-press your own to remove) and each relay pack.
 *  - **GIF** — My GIFs (≤ 2 MB ones; [onGif] reacts with the image).
 * Without a circle (or an [onGif]) it is just the Unicode picker.
 */
@Composable
fun EmojiPickerPanel(
    quick: List<String>,
    onPick: (String) -> Unit,
    modifier: Modifier = Modifier,
    circleId: String? = null,
    onGif: ((ByteArray) -> Unit)? = null,
) {
    // A tab whose emoji or GIFs can't be sent from here is shown only where that can be explained (Entitlement.showsLocked).
    val offersCustom = Entitlement.offersCustomEmoji
    val offersGif = onGif != null && Entitlement.offersGifs
    if (circleId == null || (!offersCustom && !offersGif)) { UnicodeEmojiPanel(quick, onPick, modifier); return }
    var tab by remember { mutableStateOf(0) }
    val tabs = buildList {
        add(R.string.emoji_tab_emoji)
        if (offersCustom) add(R.string.emoji_tab_custom)
        if (offersGif) add(R.string.emoji_tab_gif)
    }
    Column(modifier) {
        Row(Modifier.fillMaxWidth().padding(bottom = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            tabs.forEachIndexed { i, res ->
                Text(stringResource(res), fontSize = 13.sp,
                    fontWeight = if (tab == i) androidx.compose.ui.text.font.FontWeight.SemiBold else androidx.compose.ui.text.font.FontWeight.Normal,
                    color = if (tab == i) HavenTheme.pink else HavenTheme.textSecondary,
                    modifier = Modifier.clip(RoundedCornerShape(10.dp)).clickable { tab = i }.padding(horizontal = 10.dp, vertical = 6.dp))
            }
        }
        when (tabs.getOrNull(tab)) {
            null, R.string.emoji_tab_emoji -> UnicodeEmojiPanel(quick, onPick)
            R.string.emoji_tab_custom -> CustomEmojiTab(circleId, onPick)
            else -> MyGifsTab(onGif ?: {})
        }
    }
}

private fun readBytes(context: android.content.Context, uri: android.net.Uri, max: Long): ByteArray? = runCatching {
    context.contentResolver.openInputStream(uri)?.use { it.readNBytes((max + 1).toInt()) }
}.getOrNull()

private fun toast(context: android.content.Context, res: Int) =
    android.widget.Toast.makeText(context, res, android.widget.Toast.LENGTH_LONG).show()

internal fun rejectMessage(r: Reject): Int = when (r) {
    Reject.BAD_NAME -> R.string.emoji_err_bad_name
    Reject.NAME_TAKEN -> R.string.emoji_err_taken
    Reject.TOO_BIG, Reject.TOO_LARGE_DIMENSIONS -> R.string.emoji_err_big
    Reject.NOT_IMAGE -> R.string.emoji_err_not_image
    Reject.NOT_ANIMATED -> R.string.gif_err_not_animated
    Reject.SET_FULL, Reject.FAILED -> R.string.emoji_err_failed
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun CustomEmojiTab(circleId: String, onPick: (String) -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current
    val scope = rememberCoroutineScope()
    // The set changes when anyone adds one; relay packs arrive over HTTP, off the main thread.
    HavenNet.feedVersion.value
    RelayEmojiPacks.version.intValue
    LaunchedEffect(Unit) { withContext(Dispatchers.IO) { RelayEmojiPacks.refreshIfStale() } }
    val own = CircleEmojiStore.entries(circleId)
    val me = remember { setOf(runCatching { HavenNet.accountNodeHex }.getOrDefault(""), runCatching { HavenNet.nodeIdHex }.getOrDefault("")).filter { it.isNotEmpty() }.map { it.lowercase() } }
    var showLimit by remember { mutableStateOf(false) }
    if (showLimit) LimitSheet(com.blaineam.haven.core.Limit.CUSTOM_EMOJI, onDismiss = { showLimit = false })
    var pending by remember { mutableStateOf<ByteArray?>(null) }
    var pendingName by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<Int?>(null) }
    var removing by remember { mutableStateOf<CircleEmojiEntry?>(null) }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch(Dispatchers.IO) {
            val b = readBytes(context, uri, EmojiCaps.GIF_COMMENT_BYTES)
            if (b == null) { withContext(Dispatchers.Main) { toast(context, R.string.emoji_err_not_image) }; return@launch }
            val name = uri.lastPathSegment?.substringAfterLast('/')?.let { EmojiNames.suggest(it) } ?: ""
            withContext(Dispatchers.Main) { pending = b; pendingName = name; error = null }
        }
    }
    LazyVerticalGrid(columns = GridCells.Adaptive(48.dp), modifier = Modifier.fillMaxWidth().height(260.dp)) {
        item(span = { GridItemSpan(maxLineSpan) }, key = "h:own") {
            Text(stringResource(R.string.emoji_this_circle), fontSize = 12.sp, color = HavenTheme.textSecondary,
                modifier = Modifier.padding(top = 4.dp, bottom = 2.dp))
        }
        item(key = "add") {
            Box(Modifier.padding(4.dp).size(40.dp).clip(RoundedCornerShape(10.dp)).background(HavenTheme.card)
                .clickable { if (Entitlement.canSendCustomEmoji()) pick.launch("image/*") else showLimit = true }, contentAlignment = Alignment.Center) {
                Text("+", fontSize = 22.sp, color = HavenTheme.pink)
            }
        }
        items(own, key = { "o:${it.name}" }) { e ->
            var menu by remember { mutableStateOf(false) }
            Box(Modifier.padding(4.dp).clip(RoundedCornerShape(10.dp)).combinedClickable(
                onClick = { if (Entitlement.canSendCustomEmoji()) onPick(e.token) else showLimit = true },
                onLongClick = { if (e.author.lowercase() in me) menu = true },
            ).padding(2.dp)) {
                CustomEmojiGlyph(circleId, e, 36.dp, interactive = false)
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    DropdownMenuItem(text = { Text(stringResource(R.string.common_remove)) }, onClick = { menu = false; removing = e })
                }
            }
        }
        RelayEmojiPacks.packs().forEach { pack ->
            val packName = pack.name
            item(span = { GridItemSpan(maxLineSpan) }, key = "h:${pack.id}") {
                Text(stringResource(R.string.emoji_relay_pack, packName), fontSize = 12.sp, color = HavenTheme.textSecondary,
                    modifier = Modifier.padding(top = 8.dp, bottom = 2.dp))
            }
            items(pack.entries, key = { "r:${pack.id}:${it.name}" }) { e ->
                Box(Modifier.padding(4.dp).clip(RoundedCornerShape(10.dp)).clickable { if (Entitlement.canSendCustomEmoji()) onPick(e.token) else showLimit = true }.padding(2.dp)) {
                    CustomEmojiGlyph(circleId, e, 36.dp, interactive = false)
                }
            }
        }
    }
    pending?.let { bytes ->
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { pending = null }, containerColor = HavenTheme.card,
            title = { Text(stringResource(R.string.emoji_name_title), color = HavenTheme.textPrimary) },
            text = {
                Column {
                    OutlinedTextField(value = pendingName, onValueChange = { pendingName = it.lowercase(); error = null },
                        singleLine = true, prefix = { Text(":") }, suffix = { Text(":") },
                        colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink))
                    Text(error?.let { stringResource(it) } ?: stringResource(R.string.emoji_name_help), fontSize = 12.sp,
                        color = if (error != null) androidx.compose.ui.graphics.Color(0xFFFB7185) else HavenTheme.textSecondary,
                        modifier = Modifier.padding(top = 6.dp))
                }
            },
            confirmButton = {
                androidx.compose.material3.TextButton(onClick = {
                    val name = pendingName.trim()
                    scope.launch(Dispatchers.IO) {
                        val r = EmojiLibrary.addEmoji(circleId, name, bytes)
                        withContext(Dispatchers.Main) {
                            if (r is Ingest.Refused) error = rejectMessage(r.why) else pending = null
                        }
                    }
                }) { Text(stringResource(R.string.common_add), color = HavenTheme.pink) }
            },
            dismissButton = {
                androidx.compose.material3.TextButton(onClick = { pending = null }) {
                    Text(stringResource(R.string.common_cancel), color = HavenTheme.textSecondary)
                }
            },
        )
    }
    removing?.let { e ->
        val removeName = e.name
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { removing = null }, containerColor = HavenTheme.card,
            title = { Text(stringResource(R.string.emoji_remove_title, removeName), color = HavenTheme.textPrimary) },
            text = { Text(stringResource(R.string.emoji_remove_body), color = HavenTheme.textSecondary) },
            confirmButton = {
                androidx.compose.material3.TextButton(onClick = {
                    removing = null
                    scope.launch(Dispatchers.IO) { EmojiLibrary.removeEmoji(circleId, e.name) }
                }) { Text(stringResource(R.string.common_remove), color = HavenTheme.pink) }
            },
            dismissButton = {
                androidx.compose.material3.TextButton(onClick = { removing = null }) {
                    Text(stringResource(R.string.common_cancel), color = HavenTheme.textSecondary)
                }
            },
        )
    }
}

@Composable
private fun MyGifsTab(onGif: (ByteArray) -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current
    val scope = rememberCoroutineScope()
    var showLimit by remember { mutableStateOf(false) }
    if (showLimit) LimitSheet(com.blaineam.haven.core.Limit.GIF, onDismiss = { showLimit = false })
    MyGifs.version.intValue
    val items = MyGifs.list().filter { it.reactionEligible }
    val add = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch(Dispatchers.IO) {
            val b = readBytes(context, uri, EmojiCaps.GIF_COMMENT_BYTES)
            val why = if (b == null) Reject.NOT_IMAGE else MyGifs.save(b)
            if (why != null) withContext(Dispatchers.Main) { toast(context, rejectMessage(why)) }
        }
    }
    LazyVerticalGrid(columns = GridCells.Adaptive(72.dp), modifier = Modifier.fillMaxWidth().height(260.dp)) {
        item(key = "add") {
            Box(Modifier.padding(4.dp).size(64.dp).clip(RoundedCornerShape(10.dp)).background(HavenTheme.card)
                .clickable { add.launch("image/*") }, contentAlignment = Alignment.Center) {
                Text(stringResource(R.string.gif_add), fontSize = 11.sp, color = HavenTheme.pink)
            }
        }
        items(items, key = { it.id }) { g ->
            var poster by remember(g.id) { mutableStateOf<androidx.compose.ui.graphics.ImageBitmap?>(null) }
            LaunchedEffect(g.id) { poster = withContext(Dispatchers.IO) { decodePoster(g.file.readBytes(), 128) } }
            Box(Modifier.padding(4.dp).size(64.dp).clip(RoundedCornerShape(10.dp)).background(HavenTheme.card)
                .clickable { if (Entitlement.canSendGif()) scope.launch(Dispatchers.IO) { onGif(g.file.readBytes()) } else showLimit = true }) {
                poster?.let { androidx.compose.foundation.Image(it, null, Modifier.fillMaxSize(), contentScale = androidx.compose.ui.layout.ContentScale.Crop) }
            }
        }
        if (items.isEmpty()) item(span = { GridItemSpan(maxLineSpan) }, key = "empty") {
            Text(stringResource(R.string.gif_empty), fontSize = 12.sp, color = HavenTheme.textSecondary, modifier = Modifier.padding(8.dp))
        }
    }
}


/** Long-press menu on an animated image: "Save to My GIFs" (per-device library, ≤ 16 MB). */
@Composable
fun GifSaveMenu(circleId: String, ref: String, expanded: Boolean, onDismiss: () -> Unit) {
    if (!Entitlement.offersGifs) { LaunchedEffect(expanded) { if (expanded) onDismiss() }; return }   // nowhere to use a saved one
    val context = androidx.compose.ui.platform.LocalContext.current
    val scope = rememberCoroutineScope()
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuItem(text = { Text(stringResource(R.string.gif_save)) }, onClick = {
            onDismiss()
            scope.launch(Dispatchers.IO) {
                val bytes = com.blaineam.haven.core.LocalMedia.load(circleId, ref)
                val why = if (bytes == null) Reject.NOT_IMAGE else MyGifs.save(bytes)
                withContext(Dispatchers.Main) { toast(context, if (why == null) R.string.gif_saved else rejectMessage(why)) }
            }
        })
    }
}

package com.blaineam.haven.ui

import android.graphics.Paint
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
import com.blaineam.haven.R

/** One pickable emoji: base glyph, search name, and skin-tone / gender variants. */
data class EmojiItem(val glyph: String, val name: String, val variants: List<String>)

/**
 * Every emoji Unicode defines (generated [EmojiData]) minus any this device cannot draw yet, so a
 * fresh Unicode release never shows as an empty box on an older Android. minSdk 29 draws up to
 * Emoji 12.0; anything newer is probed against the system fonts.
 */
object EmojiCatalog {
    private const val ALWAYS_DRAWABLE = 12.0
    private val paint by lazy { Paint() }

    private fun canDraw(s: String, version: Double) = version <= ALWAYS_DRAWABLE || paint.hasGlyph(s)

    val groups: List<Pair<String, List<EmojiItem>>> by lazy {
        EmojiData.groups.mapNotNull { (name, entries) ->
            val items = entries.mapNotNull { f ->
                if (f.size < 3) return@mapNotNull null
                val ver = f[2].toDoubleOrNull() ?: 0.0
                if (!canDraw(f[0], ver)) null
                else EmojiItem(f[0], f[1], f.drop(3).filter { canDraw(it, ver) })
            }
            if (items.isEmpty()) null else name to items
        }
    }

    fun search(q: String): List<EmojiItem> {
        val needle = q.trim().lowercase()
        if (needle.isEmpty()) return emptyList()
        return groups.flatMap { it.second }.filter { it.name.contains(needle) || it.glyph == needle }
    }
}

/**
 * The reaction picker: your quick row, a search box, then the whole Unicode set in a scrolling
 * grid. Long-press an emoji with skin-tone / gender variants to choose one.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun EmojiPickerPanel(quick: List<String>, onPick: (String) -> Unit, modifier: Modifier = Modifier) {
    var query by remember { mutableStateOf("") }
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
            shape = RoundedCornerShape(18.dp),
            colors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink),
        )
        val searching = query.isNotBlank()
        val hits = remember(query) { EmojiCatalog.search(query) }
        // A glyph typed or pasted into the box that is not in the catalog (a future emoji, a
        // keyboard sticker) is still offered as-is — the old free-text behaviour.
        val literal = query.trim().takeIf { searching && hits.isEmpty() && it.any { c -> !c.isLetterOrDigit() } }
        LazyVerticalGrid(
            columns = GridCells.Adaptive(44.dp),
            modifier = Modifier.fillMaxWidth().height(260.dp),
            horizontalArrangement = Arrangement.Center,
        ) {
            if (!searching) {
                EmojiCatalog.groups.forEach { (name, items) ->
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
            item.variants.forEach { v ->
                DropdownMenuItem(text = { Text(v, fontSize = 24.sp) }, onClick = { menu = false; onPick(v) })
            }
        }
    }
}

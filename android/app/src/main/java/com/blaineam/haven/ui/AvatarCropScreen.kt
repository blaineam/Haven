package com.blaineam.haven.ui

import android.graphics.Bitmap
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.R
import com.blaineam.haven.core.AvatarCrop
import com.blaineam.haven.core.cropToAvatarB64
import com.blaineam.haven.core.loadAvatarPicture
import java.text.NumberFormat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A picture chosen for the profile photo, and the part of it in use. */
data class AvatarPicture(val bitmap: Bitmap, val crop: AvatarCrop = AvatarCrop())

/** What a screen's photo buttons do: [pick] a picture, [adjust] the one picked on this visit (null before then), or [forget] it. */
class AvatarPhotoActions(val pick: () -> Unit, val adjust: (() -> Unit)?, val forget: () -> Unit)

/**
 * The one way a profile photo is chosen, for onboarding and Edit profile alike: pick a picture, move and zoom it, use
 * it. [onUse] gets the finished photo as base64 JPEG. The picture itself is held only while the screen is open.
 */
@Composable
fun rememberAvatarPhoto(onUse: (String) -> Unit): AvatarPhotoActions {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var picture by remember { mutableStateOf<AvatarPicture?>(null) }
    var cropping by remember { mutableStateOf<AvatarPicture?>(null) }
    // The system photo picker: no storage permission, so first run never asks for one.
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) scope.launch {
            withContext(Dispatchers.IO) { loadAvatarPicture(context, uri) }?.let { cropping = AvatarPicture(it) }
        }
    }
    cropping?.let { shown ->
        AvatarCropScreen(shown, onCancel = { cropping = null }) { used ->
            picture = used
            cropping = null
            onUse(cropToAvatarB64(used.bitmap, used.crop))
        }
    }
    return AvatarPhotoActions(
        pick = { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
        adjust = picture?.let { chosen -> { cropping = chosen } },
        forget = { picture = null },
    )
}

/** Move and zoom a picture inside the circle everyone will see, before it becomes the profile photo (iOS `AvatarCropSheet`). */
@Composable
fun AvatarCropScreen(picture: AvatarPicture, onCancel: () -> Unit, onUse: (AvatarPicture) -> Unit) {
    FullScreenOverlay(onDismiss = onCancel) {
        HavenBackground {
            val image = remember(picture.bitmap) { picture.bitmap.asImageBitmap() }
            AvatarCropEditor(image, picture.crop, onCancel) { onUse(picture.copy(crop = it)) }
        }
    }
}

@Composable
internal fun AvatarCropEditor(image: ImageBitmap, start: AvatarCrop, onCancel: () -> Unit, onUse: (AvatarCrop) -> Unit) {
    val w = image.width
    val h = image.height
    var crop by remember(image) { mutableStateOf(start.clamped(w, h)) }
    val zoomBy = { f: Float -> crop = crop.zoomedTo(crop.zoom * f, w, h) }
    val percent = NumberFormat.getPercentInstance().format(crop.zoom)
    val zoomLabel = stringResource(R.string.crop_zoom)

    Column(Modifier.fillMaxSize().safeDrawingPadding().padding(20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = onCancel) { Text(stringResource(R.string.common_cancel), color = HavenTheme.textSecondary, fontSize = 15.sp) }
            BrandText(stringResource(R.string.crop_title), Modifier.weight(1f), fontSize = 20)
            TextButton(onClick = { onUse(crop) }) { Text(stringResource(R.string.common_done), color = HavenTheme.pink, fontSize = 15.sp) }
        }
        Spacer(Modifier.height(16.dp))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
            // Takes the height that is left once the words and the slider have theirs, so it all fits on its side too.
            Box(Modifier.weight(1f, fill = false).sizeIn(maxWidth = 420.dp, maxHeight = 420.dp).aspectRatio(1f)) {
                CropSurface(image, crop, percent) { change -> crop = change(crop) }
            }
            Spacer(Modifier.height(16.dp))
            Text(stringResource(R.string.crop_hint), color = HavenTheme.textSecondary, fontSize = 13.sp, textAlign = TextAlign.Center)
            Spacer(Modifier.height(8.dp))
            Row(Modifier.widthIn(max = 420.dp).fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { zoomBy(1 / AvatarCrop.ZOOM_STEP) }, enabled = crop.zoom > 1f) {
                    Icon(Icons.Filled.Remove, stringResource(R.string.crop_zoom_out), tint = HavenTheme.textSecondary)
                }
                Slider(
                    value = crop.sliderValue(w, h),
                    onValueChange = { crop = crop.zoomedTo(AvatarCrop.zoomAt(it, w, h), w, h) },
                    modifier = Modifier.weight(1f).semantics { contentDescription = zoomLabel; stateDescription = percent },
                    colors = SliderDefaults.colors(thumbColor = HavenTheme.pink, activeTrackColor = HavenTheme.pink),
                )
                IconButton(onClick = { zoomBy(AvatarCrop.ZOOM_STEP) }, enabled = crop.zoom < AvatarCrop.maxZoom(w, h)) {
                    Icon(Icons.Filled.Add, stringResource(R.string.crop_zoom_in), tint = HavenTheme.textSecondary)
                }
            }
        }
    }
}

/** The picture behind a round window. Fingers, arrow keys and TalkBack's actions all move it; + and - zoom. */
@Composable
private fun CropSurface(image: ImageBitmap, crop: AvatarCrop, percent: String, update: ((AvatarCrop) -> AvatarCrop) -> Unit) {
    val w = image.width
    val h = image.height
    // Changes go through `update`, which starts from the crop as it is now: several can arrive before the next drawing.
    val move = { x: Int, y: Int -> update { it.dragged(x * AvatarCrop.NUDGE, y * AvatarCrop.NUDGE, w, h) } }
    val zoomBy = { f: Float -> update { it.zoomedTo(it.zoom * f, w, h) } }
    val moves = listOf(
        stringResource(R.string.crop_move_left) to { move(-1, 0) },
        stringResource(R.string.crop_move_right) to { move(1, 0) },
        stringResource(R.string.crop_move_up) to { move(0, -1) },
        stringResource(R.string.crop_move_down) to { move(0, 1) },
    )
    val label = stringResource(R.string.circle_photo_label)
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }

    Canvas(
        Modifier.fillMaxSize().clip(RoundedCornerShape(22.dp))
            .semantics {
                contentDescription = label
                stateDescription = percent
                customActions = moves.map { (name, act) -> CustomAccessibilityAction(name) { act(); true } }
            }
            .focusRequester(focus)
            .onKeyEvent { e ->
                if (e.type != KeyEventType.KeyDown) return@onKeyEvent false
                when (e.key) {
                    Key.DirectionLeft -> move(-1, 0)
                    Key.DirectionRight -> move(1, 0)
                    Key.DirectionUp -> move(0, -1)
                    Key.DirectionDown -> move(0, 1)
                    Key.Plus, Key.Equals, Key.NumPadAdd -> zoomBy(AvatarCrop.ZOOM_STEP)
                    Key.Minus, Key.NumPadSubtract -> zoomBy(1 / AvatarCrop.ZOOM_STEP)
                    else -> return@onKeyEvent false
                }
                true
            }
            .focusable()
            .pointerInput(image) {
                detectTransformGestures { centroid, pan, zoom, _ ->
                    val side = size.width.toFloat()
                    // Zoom about where the fingers were, then follow them to where they are.
                    val held = (centroid - pan) / side
                    update { it.zoomedTo(it.zoom * zoom, w, h, held.x, held.y).dragged(pan.x / side, pan.y / side, w, h) }
                }
            },
    ) {
        val square = crop.square(w, h)
        val k = size.width / square.side
        withTransform({
            translate(-square.left * k, -square.top * k)
            scale(k, k, Offset.Zero)
        }) { drawImage(image) }
        // What falls outside the circle is dimmed, not hidden.
        val shade = Path().apply {
            fillType = PathFillType.EvenOdd
            addRect(Rect(Offset.Zero, size))
            addOval(Rect(Offset.Zero, size))
        }
        drawPath(shade, Color.Black.copy(alpha = 0.55f))
        val line = 2.dp.toPx()
        drawCircle(Color.White.copy(alpha = 0.9f), radius = (size.width - line) / 2, style = Stroke(line))
    }
}

package com.blaineam.haven

import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.LocalMedia
import com.blaineam.haven.ui.MediaGallery
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest

/** Around a video on its page there is its own picture, blurred: before it plays, while it plays and while it loads, in a
 *  set and alone. The clips are gray, their stills orange, the card behind them black. */
@RunWith(AndroidJUnit4::class)
class VideoFillInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val ctx = inst.targetContext
    private val made = mutableListOf<File>()

    @Before fun setUp() { LocalMedia.init(ctx) }
    @After fun tearDown() { made.forEach { it.delete() } }

    private fun hash(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
    private fun file(folder: String, name: String, bytes: ByteArray) {
        File(File(ctx.filesDir, folder).apply { mkdirs() }, name).also { made += it }.writeBytes(bytes)
    }

    /** Its media list; `opened`: played here before, so there is a file the player can read. */
    private fun video(w: Int, h: Int, here: Boolean = true, opened: Boolean): List<String> {
        val src = File(ctx.cacheDir, "fill-$w-$h.mp4")
        TestVideoFixture.make(src, w, h, frames = 30, srcBitrate = 1_000_000, rotation = 0, bright = true)
        val clip = src.readBytes() + "$here$opened${made.size}".toByteArray()
        src.delete()
        val vid = "vid_" + hash(clip)
        if (here) file("media", vid, clip)
        if (opened) file("media-plain", "$vid.mp4", clip)
        val still = ByteArrayOutputStream().also {
            Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888).apply { eraseColor(0xFFFF8000.toInt()) }.compress(Bitmap.CompressFormat.JPEG, 90, it)
        }.toByteArray() + "${made.size}".toByteArray()
        val img = "img_" + hash(still)
        file("media", img, still)
        return listOf(img, "poster:$vid:$img", vid)
    }

    /** The color of the page just inside each edge: up, down, left, right. */
    private fun edges(name: String): List<List<Int>> {
        val b = rule.onNodeWithTag("post").fetchSemanticsNode().boundsInWindow
        // The screen itself: a TextureView is not in a picture that Compose draws.
        val shot = inst.uiAutomation.takeScreenshot().copy(Bitmap.Config.ARGB_8888, false)
        val off = IntArray(2).also { a -> rule.runOnUiThread { view!!.rootView.getLocationOnScreen(a) } }
        val l = b.left.toInt() + off[0]; val t = b.top.toInt() + off[1]; val w = b.width.toInt(); val h = b.height.toInt()
        File(ctx.getExternalFilesDir(null), "fill-$name.png").outputStream().use { Bitmap.createBitmap(shot, l, t, w, h).compress(Bitmap.CompressFormat.PNG, 90, it) }
        fun at(x: Int, y: Int) = shot.getPixel(l + x, t + y).let { listOf(android.graphics.Color.red(it), android.graphics.Color.green(it), android.graphics.Color.blue(it)) }
        return listOf(at(w / 2, h / 20), at(w / 2, h * 9 / 10), at(w / 20, h / 2), at(w * 19 / 20, h / 2))
    }
    private var view: android.view.View? = null

    @Test fun theSpaceAroundAVideoIsNeverPlain() {
        val shapes = listOf(Triple("wide", 320, 176), Triple("tall", 176, 320), Triple("square", 240, 240))
        var refs by mutableStateOf(listOf<String>())
        var playing by mutableStateOf(false)
        rule.setContent {
            view = androidx.compose.ui.platform.LocalView.current
            Box(Modifier.background(Color.Black)) {
                Box(Modifier.testTag("post").width(300.dp)) {
                    androidx.compose.runtime.key(refs) { MediaGallery("default", refs, videoActive = playing, forceMuted = true) {} }
                }
            }
        }
        val wrong = mutableListOf<String>()
        for (state in listOf("playing", "before", "loading")) for (first in 0..2) for (alone in listOf(false, true)) {
            val media = (0..2).map { shapes[(first + it) % 3] }.take(if (alone) 1 else 3)
                .flatMap { video(it.second, it.third, here = state != "loading", opened = state == "playing") }
            HavenNet.learnStills(media)
            rule.runOnUiThread { playing = state == "playing"; refs = media.filter { it.startsWith("vid_") } }
            repeat(30) { rule.waitForIdle(); Thread.sleep(100) }   // the reads and the player are off the main thread
            val name = "$state-${shapes[first].first}-${if (alone) "alone" else "set"}"
            val e = edges(name)
            android.util.Log.i("VideoFill", "$name $e")
            // Playing: a frame of the clip. Not played yet, or not here: the orange still, and not the card's own white.
            val fine = { c: List<Int> -> if (state == "playing") c.max() >= 60 && c.min() < 250 else c[0] > 150 && c[2] < 120 }
            if (!e.all(fine)) wrong += "$name $e"
        }
        assertTrue("plain bars: $wrong", wrong.isEmpty())
    }
}

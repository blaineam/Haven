package com.blaineam.haven

import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.KlipyGifs
import com.blaineam.haven.core.KlipyLink
import com.blaineam.haven.core.LocalMedia
import com.blaineam.haven.ui.KlipySearchEntry
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * LIVE: needs an APK built with KLIPY_APP_KEY and a network (skipped otherwise). Consent is accepted up front, so the
 * test searches trending then "cat", picks a result, and the GIF itself is attached.
 */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class KlipyLiveInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext

    @Before fun setUp() {
        ctx.getSharedPreferences("klipy_gifs", android.content.Context.MODE_PRIVATE).edit().clear().commit()
        KlipyGifs.init(ctx)
        assumeTrue("this build has no Klipy key", KlipyGifs.searchAvailable)
        KlipyGifs.setOn(true)
    }

    @Test fun search_pick_and_attach_a_gif_from_klipy() {
        LocalMedia.init(ctx)
        val ref = androidx.compose.runtime.mutableStateOf<String?>(null)
        rule.setContent { KlipySearchEntry(visible = ref.value == null, circleId = "default", onRef = { ref.value = it }, onDismiss = {}) }
        rule.onNodeWithTag("klipy:powered").assertExists()
        rule.waitUntil(60_000) { rule.onAllNodesWithTag("klipy:result").fetchSemanticsNodes().isNotEmpty() }   // trending
        rule.onNodeWithText(KlipyLink.SEARCH_PLACEHOLDER).performTextInput("cat")
        rule.waitUntil(60_000) { rule.onAllNodesWithTag("klipy:result").fetchSemanticsNodes().isNotEmpty() }   // search
        rule.onAllNodesWithTag("klipy:result")[0].performClick()
        rule.waitUntil(60_000) { ref.value != null }
        val bytes = LocalMedia.load("default", ref.value!!)
        assertNotNull("the pick is attached as the GIF itself", bytes)
        assertTrue(String(bytes!!, 0, 4, Charsets.US_ASCII) in setOf("GIF8", "RIFF"))
    }
}

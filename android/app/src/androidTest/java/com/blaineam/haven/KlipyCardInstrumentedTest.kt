package com.blaineam.haven

import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.blaineam.haven.core.KlipyGifs
import com.blaineam.haven.core.KlipyLink
import com.blaineam.haven.ui.KlipyCard
import com.blaineam.haven.ui.LinkedText
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The received Klipy card: a placeholder that never touches the network on its own, and a tap that asks for the
 * one-time consent first. These tests never accept the dialog (accepting would fetch from Klipy), so no request is made.
 */
@RunWith(AndroidJUnit4::class)
class KlipyCardInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext
    private val res = ctx.resources
    private val url = "https://static.klipy.com/ii/abc/hello.gif#w=498&h=280"

    @Before fun setUp() {
        ctx.getSharedPreferences("klipy_gifs", android.content.Context.MODE_PRIVATE).edit().clear().commit()
        KlipyGifs.init(ctx)
    }
    @After fun tearDown() { ctx.getSharedPreferences("klipy_gifs", android.content.Context.MODE_PRIVATE).edit().clear().commit(); KlipyGifs.init(ctx) }

    @Test fun a_klipy_link_shows_the_placeholder_card() {
        rule.setContent { KlipyCard(KlipyLink.parse(url)!!) }
        rule.onNodeWithTag("klipy:card").assertIsDisplayed()
        rule.onNodeWithText(res.getString(R.string.klipy_card_label)).assertIsDisplayed()
        rule.onNodeWithText(res.getString(R.string.klipy_card_tap)).assertIsDisplayed()
    }

    @Test fun the_words_fit_inside_the_card_whatever_its_shape() {
        val shapes = listOf("w=498&h=280", "w=200&h=600", "w=900&h=200", "w=300&h=300")
        rule.setContent {
            androidx.compose.foundation.layout.Column { shapes.forEach { KlipyCard(KlipyLink.parse("https://static.klipy.com/a.gif#$it")!!) } }
        }
        val cards = rule.onAllNodesWithTag("klipy:card"); val taps = rule.onAllNodesWithText(res.getString(R.string.klipy_card_tap), useUnmergedTree = true)
        val labels = rule.onAllNodesWithText(res.getString(R.string.klipy_card_label), useUnmergedTree = true)
        cards.assertCountEquals(shapes.size)
        for (i in shapes.indices) {
            val c = cards[i].getUnclippedBoundsInRoot(); val l = labels[i].getUnclippedBoundsInRoot(); val t = taps[i].getUnclippedBoundsInRoot()
            assertTrue("${shapes[i]}: space above", l.top - c.top >= 8.dp)
            assertTrue("${shapes[i]}: space below", c.bottom - t.bottom >= 8.dp)
        }
        // For a person to look at: adb pull of the app's external files folder.
        val out = java.io.File(ctx.getExternalFilesDir(null), "klipy-cards.png")
        out.outputStream().use { rule.onRoot().captureToImage().asAndroidBitmap().compress(android.graphics.Bitmap.CompressFormat.PNG, 90, it) }
    }

    @Test fun tapping_without_consent_asks_first_and_declining_leaves_the_card_unloaded() {
        assertNull(KlipyGifs.decision)
        rule.setContent { KlipyCard(KlipyLink.parse(url)!!) }
        rule.onNodeWithTag("klipy:consentBody").assertDoesNotExist()
        rule.onNodeWithTag("klipy:card").performClick()
        rule.onNodeWithText(res.getString(R.string.klipy_consent_title)).assertIsDisplayed()
        rule.onNodeWithTag("klipy:consentBody").assertIsDisplayed()
        rule.onNodeWithTag("klipy:accept").assertIsDisplayed()
        rule.onNodeWithTag("klipy:decline").performClick()
        rule.onNodeWithTag("klipy:consentBody").assertDoesNotExist()
        rule.onNodeWithText(res.getString(R.string.klipy_card_tap)).assertIsDisplayed()
        assertFalse(KlipyGifs.isOn)
    }

    @Test fun with_the_setting_off_a_tap_still_asks_instead_of_loading() {
        KlipyGifs.setOn(false)
        rule.setContent { KlipyCard(KlipyLink.parse(url)!!) }
        rule.onNodeWithTag("klipy:card").performClick()
        rule.onNodeWithText(res.getString(R.string.klipy_consent_title)).assertIsDisplayed()
        rule.onNodeWithTag("klipy:decline").performClick()
        assertFalse(KlipyGifs.isOn)
    }

    @Test fun a_message_that_is_exactly_one_klipy_link_renders_the_card_and_other_links_stay_text() {
        rule.setContent { LinkedText(url, Color.White, 15.sp) }
        rule.onNodeWithTag("klipy:card").assertIsDisplayed()
    }

    @Test fun other_links_and_links_with_extra_text_are_ordinary_text() {
        rule.setContent {
            androidx.compose.foundation.layout.Column {
                LinkedText("https://evil.com/a.gif", Color.White, 15.sp, Modifier)
                LinkedText("look $url", Color.White, 15.sp, Modifier)
            }
        }
        rule.onNodeWithTag("klipy:card").assertDoesNotExist()
    }
}

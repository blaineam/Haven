package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.Limit
import com.blaineam.haven.ui.LimitSheet
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The Google Play build at a limit: one plain sentence and a way out, or nothing for what this build does not show. */
@RunWith(AndroidJUnit4::class)
class PlayLimitInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val res = InstrumentationRegistry.getInstrumentation().targetContext.resources

    @Test fun a_full_post_says_what_to_do_instead_and_closes() {
        var dismissed = 0
        rule.setContent { LimitSheet(Limit.POST_MEDIA, onDismiss = { dismissed++ }) }
        rule.onNodeWithTag("limit:message").assertIsDisplayed()
        rule.onNodeWithText(res.getString(R.string.limit_post_full)).assertIsDisplayed()
        rule.onNodeWithText(res.getString(R.string.common_done)).performClick()
        assertEquals(1, dismissed)
    }

    @Test fun something_this_build_does_not_offer_opens_nothing() {
        var dismissed = 0
        rule.setContent { LimitSheet(Limit.PALETTE, onDismiss = { dismissed++ }) }
        rule.waitForIdle()
        rule.onAllNodesWithTag("limit:message").fetchSemanticsNodes().let { assertEquals(0, it.size) }
        assertEquals(1, dismissed)
    }
}

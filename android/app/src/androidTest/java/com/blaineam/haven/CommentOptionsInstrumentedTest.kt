package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.ui.CommentOptions
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The ⋯ beside my own comment: it opens a menu, and only choosing Unsend there takes the comment back. */
@RunWith(AndroidJUnit4::class)
class CommentOptionsInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val res = InstrumentationRegistry.getInstrumentation().targetContext.resources

    @Test fun the_menu_offers_unsend_and_choosing_it_runs_once() {
        var unsent = 0
        rule.setContent { CommentOptions { unsent++ } }
        rule.onNodeWithText(res.getString(R.string.circle_comment_unsend)).assertDoesNotExist()
        rule.onNodeWithContentDescription(res.getString(R.string.circle_comment_options_cd)).assertIsDisplayed().performClick()
        assertEquals("opening the menu takes nothing back", 0, unsent)
        rule.onNodeWithText(res.getString(R.string.circle_comment_unsend)).assertIsDisplayed().performClick()
        assertEquals(1, unsent)
        rule.onNodeWithText(res.getString(R.string.circle_comment_unsend)).assertDoesNotExist()
    }
}

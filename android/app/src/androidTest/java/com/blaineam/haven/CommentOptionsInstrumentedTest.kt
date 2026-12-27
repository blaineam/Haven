package com.blaineam.haven

import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.ui.CommentOptions
import com.blaineam.haven.ui.PostCard
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.haven_ffi.FeedCommentFfi
import uniffi.haven_ffi.FeedItemFfi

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

    /** In a post: only my own comment has a ⋯, at the end of its line; one taken back reads "unsent" and has nothing left to press. */
    @Test fun only_my_own_comment_that_is_still_there_has_the_menu() {
        val long = "a longer comment of mine that needs more than one line on a phone, so the button has to keep its place"
        val comments = listOf(
            FeedCommentFfi("k1", "bbbbbbbb", false, 1uL, "from a friend", emptyList(), false, false, emptyList()),
            FeedCommentFfi("k2", "aaaaaaaa", true, 2uL, long, emptyList(), false, false, emptyList()),
            FeedCommentFfi("k3", "aaaaaaaa", true, 3uL, "", emptyList(), false, true, emptyList()),
        )
        val post = FeedItemFfi("p1", "bbbbbbbb", false, 1uL, "a post", emptyList(), null, false, false, false, false, comments, emptyList(), null)
        rule.setContent { PostCard(post) }
        val menus = rule.onAllNodesWithContentDescription(res.getString(R.string.circle_comment_options_cd), useUnmergedTree = true)
        menus.assertCountEquals(1)
        rule.onNodeWithText(res.getString(R.string.circle_comment_unsent), useUnmergedTree = true).assertIsDisplayed()
        val m = menus[0].getUnclippedBoundsInRoot()
        assertTrue("the button is on screen beside long words", m.right <= rule.onRoot().getUnclippedBoundsInRoot().right && m.right - m.left >= 14.dp)
        // For a person to look at: adb pull of the app's external files folder.
        java.io.File(InstrumentationRegistry.getInstrumentation().targetContext.getExternalFilesDir(null), "comment-options.png").outputStream().use {
            rule.onRoot().captureToImage().asAndroidBitmap().compress(android.graphics.Bitmap.CompressFormat.PNG, 90, it)
        }
    }
}

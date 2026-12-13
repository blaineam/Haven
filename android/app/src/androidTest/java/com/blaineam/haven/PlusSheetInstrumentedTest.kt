package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.Entitlement
import com.blaineam.haven.core.PlusPolicy
import com.blaineam.haven.ui.PlusSheet
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The Haven Plus sheet on Android: this build sells nothing (no Play Billing), so the sheet carries no product rows or
 * Restore button; the optional-support note and a way out are on it in every state, and an entitled state shows the
 * status line.
 * The media limits (180 s free, 900 s paid) are covered by PlusPolicyTest.
 */
@RunWith(AndroidJUnit4::class)
class PlusSheetInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext
    private val res = ctx.resources

    @Before fun setUp() { Entitlement.init(ctx); Entitlement.setLicensed(false) }
    @After fun tearDown() { Entitlement.setLicensed(false) }

    @Test fun the_sheet_carries_the_optional_note_and_no_purchase_controls() {
        rule.setContent { PlusSheet(onDismiss = {}) }
        rule.onNodeWithTag("plus:note").assertIsDisplayed()
        val note = res.getString(R.string.plus_support_note)
        assertTrue("the note says Plus is optional", note.contains("optional"))
        rule.onNodeWithText(note).assertIsDisplayed()
        rule.onNodeWithTag("plus:restore").assertDoesNotExist()
        for (id in listOf(PlusPolicy.PRODUCT_YEARLY, PlusPolicy.PRODUCT_LIFETIME)) {
            rule.onNodeWithTag("plus:$id").assertDoesNotExist()
        }
    }

    @Test fun done_dismisses_the_sheet() {
        var dismissed = 0
        rule.setContent { PlusSheet(onDismiss = { dismissed++ }) }
        rule.onNodeWithText(res.getString(R.string.common_done)).performClick()
        assertEquals(1, dismissed)
    }

    @Test fun an_entitled_state_shows_the_active_or_included_status_and_keeps_the_note() {
        Entitlement.setLicensed(true)
        rule.setContent { PlusSheet(onDismiss = {}) }
        val status = if (Entitlement.isGrandfathered) R.string.plus_status_grandfathered else R.string.plus_status_active
        rule.onNodeWithText(res.getString(status)).assertIsDisplayed()
        rule.onNodeWithTag("plus:note").assertIsDisplayed()
        rule.onNodeWithTag("plus:restore").assertDoesNotExist()   // no purchase controls, even when entitled
    }
}

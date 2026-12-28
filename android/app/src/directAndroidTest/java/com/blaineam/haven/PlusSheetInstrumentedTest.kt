package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.Entitlement
import com.blaineam.haven.ui.PlusSheet
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The Haven Plus sheet of the direct Android build: two ways to buy (on Stripe's page) and the licence-code box while
 * Plus is not held, neither once it is; the optional-support note and a way out are on it in every state.
 * The media limits (180 s free, 900 s paid) are covered by PlusPolicyTest.
 */
@RunWith(AndroidJUnit4::class)
class PlusSheetInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext
    private val res = ctx.resources

    @Before fun setUp() { Entitlement.setLicensed(false) }
    @After fun tearDown() { Entitlement.setLicensed(false) }

    @Test fun the_sheet_carries_the_optional_note_and_both_ways_to_buy() {
        rule.setContent { PlusSheet(onDismiss = {}) }
        rule.onNodeWithTag("plus:note").performScrollTo().assertIsDisplayed()
        val note = res.getString(R.string.plus_support_note)
        assertTrue("the note says Plus is optional", note.contains("optional"))
        rule.onNodeWithText(note).performScrollTo().assertIsDisplayed()
        for (tag in listOf("plus:buy-yearly", "plus:buy-once", "plus:code")) rule.onNodeWithTag(tag).assertExists()
    }

    @Test fun done_dismisses_the_sheet() {
        var dismissed = 0
        rule.setContent { PlusSheet(onDismiss = { dismissed++ }) }
        rule.onNodeWithText(res.getString(R.string.common_done)).performScrollTo().performClick()
        assertEquals(1, dismissed)
    }

    @Test fun an_entitled_state_shows_the_active_or_included_status_and_keeps_the_note() {
        Entitlement.setLicensed(true)
        rule.setContent { PlusSheet(onDismiss = {}) }
        rule.onNodeWithText(res.getString(R.string.plus_status_active)).performScrollTo().assertIsDisplayed()
        rule.onNodeWithTag("plus:note").performScrollTo().assertIsDisplayed()
        for (tag in listOf("plus:buy-yearly", "plus:buy-once", "plus:code")) rule.onNodeWithTag(tag).assertDoesNotExist()   // nothing left to buy
    }
}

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
 * The Haven Plus paywall on Android: the optional-support note, all three products, Restore and a way out are
 * on the sheet in every state, and a purchase flips the status line. Play Billing itself is not reachable from an
 * emulator without a licensed account, so prices read "Unavailable" here; the sheet must stay usable anyway.
 * The media limits (180 s free, 900 s paid) are covered by PlusPolicyTest.
 */
@RunWith(AndroidJUnit4::class)
class PlusSheetInstrumentedTest {
    @get:Rule val rule = createComposeRule()
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext
    private val res = ctx.resources

    @Before fun setUp() { Entitlement.init(ctx); Entitlement.setPurchased(false) }
    @After fun tearDown() { Entitlement.setPurchased(false) }

    @Test fun every_paywall_carries_the_optional_note_restore_and_three_products() {
        rule.setContent { PlusSheet(onDismiss = {}) }
        rule.onNodeWithTag("plus:note").assertIsDisplayed()
        val note = res.getString(R.string.plus_support_note)
        assertTrue("the note says Plus is optional", note.contains("optional"))
        rule.onNodeWithText(note).assertIsDisplayed()
        rule.onNodeWithTag("plus:restore").assertIsDisplayed()
        for (id in listOf(PlusPolicy.PRODUCT_MONTHLY, PlusPolicy.PRODUCT_YEARLY, PlusPolicy.PRODUCT_LIFETIME)) {
            rule.onNodeWithTag("plus:$id").assertIsDisplayed()
        }
    }

    @Test fun done_dismisses_the_sheet() {
        var dismissed = 0
        rule.setContent { PlusSheet(onDismiss = { dismissed++ }) }
        rule.onNodeWithText(res.getString(R.string.common_done)).performClick()
        assertEquals(1, dismissed)
    }

    @Test fun a_purchase_shows_the_active_or_included_status_and_keeps_the_note() {
        Entitlement.setPurchased(true)
        rule.setContent { PlusSheet(onDismiss = {}) }
        val status = if (Entitlement.isGrandfathered) R.string.plus_status_grandfathered else R.string.plus_status_active
        rule.onNodeWithText(res.getString(status)).assertIsDisplayed()
        rule.onNodeWithTag("plus:note").assertIsDisplayed()
        rule.onNodeWithTag("plus:restore").assertIsDisplayed()
    }
}

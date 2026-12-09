package com.blaineam.haven

import androidx.compose.material3.Text
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertDoesNotExist
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.blaineam.haven.core.TermsGateState
import com.blaineam.haven.core.TermsKv
import com.blaineam.haven.ui.TermsGate
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The terms gate as the user sees it. Run in the device-QA guest, never on the dev Mac. */
@RunWith(AndroidJUnit4::class)
class TermsGateInstrumentedTest {
    @get:Rule val rule = createComposeRule()

    private class Kv(var v: Int) : TermsKv {
        override fun getInt(key: String, default: Int) = if (key == TermsGateState.KEY_VERSION) v else default
        override fun getLong(key: String, default: Long) = default
        override fun putAcceptance(version: Int, atMillis: Long) { v = version }
    }

    @Test fun contentIsHiddenUntilTheUserAgrees() {
        val gate = TermsGateState(Kv(0), current = 2)
        rule.setContent { TermsGate(gate) { Text("APP CONTENT") } }
        rule.onNodeWithTag("termsGate").assertIsDisplayed()
        rule.onNodeWithText("APP CONTENT").assertDoesNotExist()
        rule.onNodeWithTag("termsAgree").performClick()
        rule.onNodeWithText("APP CONTENT").assertIsDisplayed()
    }

    @Test fun anOlderAcceptanceIsAskedAgain() {
        val gate = TermsGateState(Kv(1), current = 2)
        rule.setContent { TermsGate(gate) { Text("APP CONTENT") } }
        rule.onNodeWithTag("termsGate").assertIsDisplayed()
    }

    @Test fun aCurrentAcceptanceGoesStraightThrough() {
        val gate = TermsGateState(Kv(2), current = 2)
        rule.setContent { TermsGate(gate) { Text("APP CONTENT") } }
        rule.onNodeWithTag("termsGate").assertDoesNotExist()
        rule.onNodeWithText("APP CONTENT").assertIsDisplayed()
    }
}

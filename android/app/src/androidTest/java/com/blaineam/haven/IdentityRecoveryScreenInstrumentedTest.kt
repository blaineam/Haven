package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import com.blaineam.haven.ui.HavenAppTheme
import com.blaineam.haven.ui.IdentityRecoveryScreen
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class IdentityRecoveryScreenInstrumentedTest {
    @get:Rule val rule = createComposeRule()

    private var tries = 0
    private var erases = 0

    private fun show(tryAgain: () -> Boolean = { tries++; false }, erase: (done: (Boolean) -> Unit) -> Unit = { done -> erases++; done(true) }) =
        rule.setContent { HavenAppTheme { IdentityRecoveryScreen(onTryAgain = tryAgain, onErase = erase) } }

    @Test fun explains_the_problem_and_offers_both_actions_without_touching_anything() {
        show()
        rule.onNodeWithTag("recoveryTitle").assertIsDisplayed()
        rule.onNodeWithTag("recoveryBody").assertIsDisplayed()
        rule.onNodeWithTag("recoveryTryAgain").assertIsDisplayed()
        rule.onNodeWithTag("recoveryErase").assertIsDisplayed()
        assertEquals(0, tries); assertEquals(0, erases)
    }

    @Test fun try_again_reruns_the_open_and_says_so_when_it_still_fails() {
        show()
        rule.onNodeWithTag("recoveryTryAgain").performClick()
        assertEquals(1, tries)
        rule.onNodeWithTag("recoveryRetryFailed").assertIsDisplayed()
        assertEquals(0, erases)
    }

    @Test fun a_successful_try_again_shows_no_failure_message() {
        var ok = 0
        show(tryAgain = { ok++; true })
        rule.onNodeWithTag("recoveryTryAgain").performClick()
        assertEquals(1, ok)
        rule.onNodeWithTag("recoveryRetryFailed").assertDoesNotExist()
    }

    @Test fun erase_needs_the_second_confirmation_and_cancel_erases_nothing() {
        show()
        rule.onNodeWithTag("recoveryErase").performClick()
        assertEquals("tapping erase alone must not wipe", 0, erases)
        rule.onNodeWithTag("recoveryEraseConfirm").assertIsDisplayed()
        rule.onNodeWithTag("recoveryEraseCancel").performClick()
        assertEquals(0, erases)
        rule.onNodeWithTag("recoveryEraseConfirm").assertDoesNotExist()
    }

    @Test fun confirming_erase_runs_the_wipe_exactly_once() {
        show()
        rule.onNodeWithTag("recoveryErase").performClick()
        rule.onNodeWithTag("recoveryEraseConfirm").performClick()
        assertEquals(1, erases)
        rule.onNodeWithTag("recoveryEraseFailed").assertDoesNotExist()
    }

    @Test fun a_failed_wipe_is_shown_and_the_screen_stays() {
        show(erase = { done -> erases++; done(false) })
        rule.onNodeWithTag("recoveryErase").performClick()
        rule.onNodeWithTag("recoveryEraseConfirm").performClick()
        assertTrue(erases == 1)
        rule.onNodeWithTag("recoveryEraseFailed").assertIsDisplayed()
        rule.onNodeWithTag("recoveryTryAgain").assertIsDisplayed()
    }
}

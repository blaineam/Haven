package com.blaineam.haven.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AnswerTokenTest {
    @Test fun theNotificationsOwnTokenAnswers() = assertTrue(AnswerToken.accepts(AnswerToken.value))

    @Test fun aBareExtraOrAGuessDoesNot() {
        assertFalse(AnswerToken.accepts(null))
        assertFalse(AnswerToken.accepts(""))
        assertFalse(AnswerToken.accepts("true"))
        assertFalse(AnswerToken.accepts(AnswerToken.value.dropLast(1)))
    }

    @Test fun theTokenIsLongAndHex() {
        assertTrue(AnswerToken.value.length == 32 && AnswerToken.value.all { it in "0123456789abcdef" })
    }
}

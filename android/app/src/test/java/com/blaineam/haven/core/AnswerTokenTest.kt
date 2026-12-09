package com.blaineam.haven.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class AnswerTokenTest {
    @After fun reset() = AnswerToken.use(null)

    private class Mem(var v: String? = null) : AnswerToken.Store {
        override fun read() = v
        override fun write(value: String) { v = value }
    }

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

    /** A notification posted by an earlier process carries the token that process used; the new process must accept it. */
    @Test fun aTokenSurvivesAProcessRestart() {
        val disk = Mem()
        AnswerToken.use(disk)
        val first = AnswerToken.value
        assertEquals(first, disk.v)
        // New process: nothing in memory, the same private storage.
        AnswerToken.use(disk)
        assertEquals(first, AnswerToken.value)
        assertTrue(AnswerToken.accepts(first))
    }

    @Test fun aFreshInstallMintsANewOneAndRefusesTheOldNotification() {
        val oldInstall = Mem()
        AnswerToken.use(oldInstall)
        val old = AnswerToken.value
        AnswerToken.use(Mem())   // clear data / reinstall: empty storage
        assertNotEquals(old, AnswerToken.value)
        assertFalse(AnswerToken.accepts(old))
    }

    @Test fun aDamagedStoredValueIsReplacedNotTrusted() {
        val disk = Mem("not-a-token")
        AnswerToken.use(disk)
        val v = AnswerToken.value
        assertTrue(v.length == 32 && v.all { it in "0123456789abcdef" })
        assertEquals(v, disk.v)
        assertFalse(AnswerToken.accepts("not-a-token"))
    }
}

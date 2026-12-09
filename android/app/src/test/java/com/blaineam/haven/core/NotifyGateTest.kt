package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotifyGateTest {
    private val alice = "a1b2c3d4e5f60718" + "0".repeat(48)
    private val bob = "b0b0b0b0b0b0b0b0" + "1".repeat(48)

    @Test
    fun aMemberMayBeNamed() {
        assertTrue(NotifyAuthor.mayName(alice.take(16), listOf(alice, bob), emptyList()))
        assertTrue("prefix match is case-blind", NotifyAuthor.isMember(alice.take(16).uppercase(), listOf(alice)))
    }

    @Test
    fun aNonMemberOrBlockedAuthorGetsTheGenericBanner() {
        assertFalse(NotifyAuthor.mayName(alice.take(16), listOf(bob), emptyList()))
        assertFalse(NotifyAuthor.mayName(alice.take(16), listOf(alice), listOf(alice)))
    }

    @Test
    fun unknownOrAmbiguousAuthorsFailClosed() {
        assertFalse("no member list read", NotifyAuthor.mayName(alice.take(16), emptyList(), emptyList()))
        assertFalse("empty prefix would match everyone", NotifyAuthor.isMember("", listOf(alice)))
        assertFalse("too-short prefix", NotifyAuthor.isMember(alice.take(NotifyAuthor.MIN_PREFIX - 1), listOf(alice)))
    }

    @Test
    fun aRepeatedIdIsRefusedPerSender() {
        val w = SeenWindow()
        assertTrue(w.admit("alice", "c:1"))
        assertFalse(w.admit("alice", "c:1"))
        assertTrue("windows are per sender", w.admit("bob", "c:1"))
    }

    @Test
    fun theWindowIsBoundedPerSenderAndInSenders() {
        val w = SeenWindow(perSenderCap = 4, senderCap = 3)
        for (i in 0 until 10) w.admit("alice", "m$i")
        assertEquals(4, w.countFor("alice"))
        assertFalse(w.contains("alice", "m0"))
        assertTrue(w.contains("alice", "m9"))
        for (s in listOf("s1", "s2", "s3", "s4")) w.admit(s, "x")
        assertEquals(3, w.senderCount())
        assertFalse("least recently active sender fell out", w.contains("alice", "m9"))
    }

    @Test
    fun aFloodFromOneSenderDoesNotEvictAnother() {
        val w = SeenWindow(perSenderCap = 4, senderCap = 8)
        w.admit("bob", "keep")
        for (i in 0 until 100) w.admit("mallory", "j$i")
        assertTrue(w.contains("bob", "keep"))
        assertFalse(w.admit("bob", "keep"))
    }

    @Test
    fun theWindowSurvivesARestart() {
        val w = SeenWindow()
        w.admit("alice", "dm:x:1"); w.admit("alice", "dm:x:2"); w.admit("bob", "c:9")
        val back = SeenWindow.decode(w.encode())
        assertFalse(back.admit("alice", "dm:x:2"))
        assertFalse(back.admit("bob", "c:9"))
        assertTrue(back.admit("bob", "c:10"))
    }

    @Test
    fun aDamagedFileLoadsWhatItCanAndNeverThrows() {
        val back = SeenWindow.decode("\t\nonlysender\nalice\tm1\n\u0000garbage")
        assertFalse(back.admit("alice", "m1"))
        assertEquals(0, SeenWindow.decode(null).senderCount())
        assertEquals(0, SeenWindow.decode("").senderCount())
    }

    @Test
    fun theOldFlatSetMigratesWithoutRenotifying() {
        val w = SeenWindow.fromLegacy(listOf("c:1", "c:2", "bad\tid", ""))
        assertFalse(w.admit(SeenWindow.LEGACY_SENDER, "c:1"))
        assertEquals(2, w.countFor(SeenWindow.LEGACY_SENDER))
    }

    @Test
    fun aDmIsHiddenWhenItsThreadOrTheMessagesTabIsLocked() {
        val locked = setOf(DEFAULT_CIRCLE)
        assertTrue(CircleLock.contentHidden("dm:aa-bb", locked::contains))
        assertTrue(CircleLock.contentHidden("dm:aa-bb", setOf("dm:aa-bb")::contains))
        assertFalse(CircleLock.contentHidden("dm:aa-bb", emptySet<String>()::contains))
        assertFalse("a feed circle is not hidden by the Messages lock", CircleLock.contentHidden("family", locked::contains))
        assertTrue(CircleLock.contentHidden("family", setOf("family")::contains))
    }
}

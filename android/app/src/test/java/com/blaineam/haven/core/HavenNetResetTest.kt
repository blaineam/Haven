package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File

/**
 * Starting over must hand the next identity a clean device: nothing of the previous account's contacts, relays, read
 * marks, seen-sets or engine state may survive. Plus the handshakes this device initiated, which persist until answered.
 */
class HavenNetResetTest {
    private val env = NetEnv()
    private val friend = "f1".repeat(32)

    @Before fun setUp() { env.up() }
    @After fun tearDown() { env.down() }

    @Suppress("UNCHECKED_CAST") private fun initiated() = NetEnv.field("initiated").get(HavenNet) as MutableMap<String, String>
    @Suppress("UNCHECKED_CAST") private fun initiatedAt() = NetEnv.field("initiatedAt").get(HavenNet) as MutableMap<String, Long>

    /** No Keystore on the JVM, so the state is saved the way a device that can't seal saves it. */
    @Test fun an_earlier_history_comes_back_when_asked_and_stays_back() {
        val big = ByteArray(40_000) { 7 }
        env.social.exported = big
        assertTrue(HavenNet.saveNowForTest())
        assertNull(HavenNet.historyCopyKeptAt())
        env.social.exported = ByteArray(9_000) { 8 }
        assertTrue(HavenNet.saveNowForTest())
        assertTrue(HavenNet.historyCopyKeptAt()!! > 0)

        fun circle(id: String) = uniffi.haven_ffi.CircleInfoFfi(id, "n", 1u)
        val dm = "dm:${env.me}-$friend"
        env.social.circleList = listOf(circle("default"))
        CircleDeletion.markDeleted("c1left"); CircleDeletion.markDeleted(dm)
        env.ctx.prefs("haven.dm").data["cleared.$dm"] = 5L
        HavenNet.blocked.add(friend)
        CircleRemovals.add("c1left", "e5".repeat(32))
        val merged = ArrayList<ByteArray>()
        env.social.earlierCopy = { merged += it; false }
        assertFalse("a copy that can't be used stays", HavenNet.restoreHistoryCopy())
        assertTrue(HavenNet.historyCopyKeptAt() != null)
        env.social.earlierCopy = { merged += it; env.social.circleList = listOf(circle("default"), circle("c1left"), circle(dm)); true }
        env.social.calls.clear()
        assertTrue(HavenNet.restoreHistoryCopy())
        assertTrue(merged.all { it.contentEquals(big) })
        assertFalse("or the next sync would take it away again", CircleDeletion.isDeleted("c1left"))
        assertTrue("a conversation deleted by hand stays deleted", CircleDeletion.isDeleted(dm))
        assertEquals(listOf("leave $dm", "block $friend", "removeMember c1left ${"e5".repeat(32)}"),
            env.social.calls.filter { c -> listOf("leave", "block", "removeMember").any { c.startsWith(it) } })
        assertNull("used once", HavenNet.historyCopyKeptAt())
    }

    @Suppress("UNCHECKED_CAST")
    @Test fun a_reset_wipes_contacts_relays_seen_keys_prefs_and_the_engine_state_file() {
        HavenNet.contacts.add(Contact(friend, "Pat", "v"))
        HavenNet.blocked.add("e5".repeat(32))
        env.seen().let { (it as MutableSet<String>).add("haven/mailbox/default/abc") }
        env.bindCircleRelay("default")
        val stateFile = File(env.ctx.filesDir, "haven_social_state_${env.me}.bin").apply { writeBytes(byteArrayOf(1)) }
        val sealedFile = File(env.ctx.filesDir, "haven_social_state_${env.me}.sealed").apply { writeBytes(byteArrayOf(2)) }
        val kept = listOf("week-1700000000-abcd1234", "unreadable-1700000000000").map {
            File(env.ctx.filesDir, "haven_social_state_${env.me}.$it").apply { writeBytes(byteArrayOf(3)) }
        }
        val anothers = File(env.ctx.filesDir, "haven_social_state_${"c3".repeat(32)}.week-1700000000-abcd1234").apply { writeBytes(byteArrayOf(4)) }
        val seenFile = File(env.ctx.filesDir, "haven_mailbox_seen.txt").apply { writeText("x") }
        env.ctx.prefs("haven.contacts").data["contacts"] = "[{}]"
        env.ctx.prefs("haven.notified").data["notifiedIds"] = "x"
        HavenNet.activeCircle.value = "c1other"
        val version = HavenNet.feedVersion.value
        HavenNet.reset()
        assertTrue(HavenNet.contacts.isEmpty() && HavenNet.blocked.isEmpty() && HavenNet.pending.isEmpty())
        assertTrue(env.seen().isEmpty())
        assertTrue(env.entries().isEmpty())
        assertNull(HavenNet.defaultRelay())
        assertTrue("no earlier version of this history either", kept.none { it.exists() })
        assertTrue("another identity's is not touched", anothers.exists())
        assertFalse(stateFile.exists()); assertFalse(sealedFile.exists()); assertFalse(seenFile.exists())
        assertTrue(env.ctx.prefs("haven.contacts").data.isEmpty())
        assertTrue(env.ctx.prefs("haven.notified").data.isEmpty())
        assertEquals(DEFAULT_CIRCLE, HavenNet.activeCircle.value)
        assertTrue("and the feed recomposes", HavenNet.feedVersion.value > version)
        assertFalse(HavenNet.hasRelay())
    }

    @Test fun handshakes_this_device_started_survive_a_restart_with_their_start_time() {
        initiated()[friend] = "beef"; initiatedAt()[friend] = 1234L
        NetEnv.call("saveInitiated")
        initiated().clear(); initiatedAt().clear()
        NetEnv.call("loadInitiated")
        assertEquals("beef", initiated()[friend])
        assertEquals(1234L, initiatedAt()[friend])
    }

    @Test fun forgetting_a_handshake_removes_both_halves_and_persists() {
        initiated()[friend] = "beef"; initiatedAt()[friend] = 1L
        NetEnv.call("forgetInitiated", friend)
        assertTrue(initiated().isEmpty() && initiatedAt().isEmpty())
        initiated().clear()
        NetEnv.call("loadInitiated")
        assertTrue("the removal was saved", initiated().isEmpty())
        NetEnv.call("forgetInitiated", friend)   // already gone: no-op
    }
}

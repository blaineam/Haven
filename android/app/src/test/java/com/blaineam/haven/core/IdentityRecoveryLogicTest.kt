package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityRecoveryLogicTest {
    private fun ctx() = FakeContext()

    @Test fun a_failing_open_blocks_and_a_later_working_open_unblocks() {
        var fail = true
        val c = ctx()
        assertFalse(IdentityGate.open(c) { if (fail) throw IllegalStateException("identity store migration incomplete") })
        assertTrue(IdentityGate.blocked)
        fail = false
        assertTrue(IdentityGate.open(c) { })        // "Try again" re-runs the open
        assertFalse(IdentityGate.blocked)
    }

    @Test fun every_kind_of_open_failure_is_caught_by_the_gate() {
        val c = ctx()
        for (e in listOf<Exception>(IllegalStateException("x"), SecurityException("x"), java.security.GeneralSecurityException("x"), RuntimeException("x"))) {
            assertFalse(IdentityGate.open(c) { throw e }); assertTrue(IdentityGate.blocked)
        }
        IdentityGate.open(c) { }
    }

    @Test fun erase_removes_every_store_and_key_and_reports_nothing_left() {
        val stores = mutableSetOf("a", "a.ks", "b", "b.ks"); val keys = mutableSetOf("aes", "mac", "master")
        IdentityPrefsMigration.eraseWith(listOf("a", "b"), { stores.remove(it) }, { it in stores }, listOf("aes", "mac", "master"), { keys.remove(it) }, { it in keys })
        assertTrue(stores.isEmpty()); assertTrue(keys.isEmpty())
    }

    @Test fun erase_tolerates_missing_stores_and_keys() {
        IdentityPrefsMigration.eraseWith(listOf("a"), { error("not there") }, { false }, listOf("aes"), { error("no alias") }, { false })
    }

    @Test fun an_erase_that_leaves_anything_behind_throws_so_nothing_restarts() {
        val e = assertThrows(IllegalStateException::class.java) {
            IdentityPrefsMigration.eraseWith(listOf("a"), { }, { it == "a.ks" }, listOf("aes"), { }, { true })
        }
        assertTrue(e.message!!.contains("incomplete"))
        // …and wired through the same skeleton as Start over, a failed erase touches nothing else and does not restart.
        val calls = ArrayList<String>()
        val ok = startOverWith({ IdentityPrefsMigration.eraseWith(listOf("a"), { }, { true }, emptyList(), { }, { false }) }, { calls += "rest" }, { calls += "restart" })
        assertFalse(ok); assertEquals(emptyList<String>(), calls)
    }

    @Test fun app_storage_wipe_removes_all_prefs_and_directory_contents_and_survives_failures() {
        val d1 = java.nio.file.Files.createTempDirectory("w1").toFile().also { java.io.File(it, "a/b").mkdirs(); java.io.File(it, "a/b/x.bin").writeText("x"); java.io.File(it, "y").writeText("y") }
        val d2 = java.nio.file.Files.createTempDirectory("w2").toFile().also { java.io.File(it, "z").writeText("z") }
        val deleted = ArrayList<String>()
        wipeAppStorageWith({ listOf("haven.contacts", "haven.dm", "boom") }, { if (it == "boom") error("x") else deleted += it },
            listOf(d1, java.io.File("/does/not/exist"), d2))
        assertEquals(listOf("haven.contacts", "haven.dm"), deleted)
        assertTrue(d1.listFiles()!!.isEmpty()); assertTrue(d2.listFiles()!!.isEmpty())
    }
}

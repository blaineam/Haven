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
        assertFalse(IdentityGate.open(c, markerPending = { false }) { if (fail) throw IllegalStateException("identity store migration incomplete") })
        assertTrue(IdentityGate.blocked)
        fail = false
        assertTrue(IdentityGate.open(c, markerPending = { false }) { })        // "Try again" re-runs the open
        assertFalse(IdentityGate.blocked)
    }

    @Test fun every_kind_of_open_failure_is_caught_by_the_gate() {
        val c = ctx()
        for (e in listOf<Throwable>(IllegalStateException("x"), SecurityException("x"), java.security.GeneralSecurityException("x"), RuntimeException("x"), UnsatisfiedLinkError("x"))) {
            assertFalse(IdentityGate.open(c, markerPending = { false }) { throw e }); assertTrue(IdentityGate.blocked)
        }
        IdentityGate.open(c, markerPending = { false }) { }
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
        val ok = IdentityErase.run(tmp(), { IdentityPrefsMigration.eraseWith(listOf("a"), { }, { true }, emptyList(), { }, { false }) }, { calls += "rest" }, { calls += "restart" })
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

    // ---- F1: re-probe before destroying -------------------------------------------------------------

    @Test fun a_store_that_opens_on_the_reprobe_is_never_erased() {
        var probes = 0; var erased = false
        val out = IdentityErase.guarded(probe = { if (++probes < 3) error("transient") }, sleep = {}) { erased = true; true }
        assertEquals(IdentityErase.Outcome.OPENABLE, out); assertFalse(erased); assertEquals(3, probes)
    }

    @Test fun a_store_that_still_fails_after_every_reprobe_is_erased_once() {
        var probes = 0; var erased = 0; var slept = 0
        val out = IdentityErase.guarded(probe = { probes++; error("locked") }, sleep = { slept++ }) { erased++; true }
        assertEquals(IdentityErase.Outcome.ERASED, out); assertEquals(3, probes); assertEquals(2, slept); assertEquals(1, erased)
    }

    @Test fun a_failed_erase_is_reported_as_failed() {
        assertEquals(IdentityErase.Outcome.FAILED, IdentityErase.guarded(probe = { error("x") }, sleep = {}) { false })
    }

    // ---- F2: crash-safe erase -----------------------------------------------------------------------

    private fun tmp() = java.nio.file.Files.createTempDirectory("erase").toFile()

    @Test fun keys_are_deleted_before_any_store_file() {
        val order = ArrayList<String>()
        IdentityPrefsMigration.eraseWith(listOf("a"), { order += "store:$it" }, { false }, listOf("aes", "mac"), { order += "key:$it" }, { false })
        assertEquals(listOf("key:aes", "key:mac", "store:a", "store:a.ks"), order)
    }

    @Test fun the_marker_is_written_before_the_identity_is_touched_and_survives_the_restart() {
        val dir = tmp(); val steps = ArrayList<String>()
        val ok = IdentityErase.run(dir,
            eraseIdentity = { steps += "identity:marker=${IdentityErase.pending(dir)}" },
            wipeRest = { steps += "rest:marker=${IdentityErase.pending(dir)}" },
            restart = { steps += "restart:marker=${IdentityErase.pending(dir)}" })
        assertTrue(ok)
        assertEquals(listOf("identity:marker=true", "rest:marker=true", "restart:marker=true"), steps)
    }

    @Test fun a_kill_after_the_first_phase_is_resumed_at_the_next_launch() {
        val dir = tmp()
        // Launch 1: identity erased, then the process dies before the rest (the marker stays).
        IdentityErase.begin(dir)
        assertTrue(IdentityErase.pending(dir))
        // Launch 2: the marker is found and the erase is completed BEFORE anything reads the identity.
        val steps = ArrayList<String>()
        assertTrue(IdentityErase.resume(dir, { steps += "identity" }, { steps += "storage" }, { true }))
        assertEquals(listOf("identity", "storage"), steps)
        assertFalse(IdentityErase.pending(dir))
        assertFalse("nothing pending, nothing to resume", IdentityErase.resume(dir, { error("no") }, { error("no") }, { error("no") }))
    }

    @Test fun a_resume_that_fails_keeps_the_marker_so_it_is_retried() {
        val dir = tmp(); IdentityErase.begin(dir)
        assertThrows(IllegalStateException::class.java) { IdentityErase.resume(dir, { throw IllegalStateException("keystore") }, { }, { true }) }
        assertTrue(IdentityErase.pending(dir))
    }

    @Test fun a_failed_identity_erase_clears_the_marker_and_never_restarts() {
        val dir = tmp(); var restarted = false; var restWiped = false
        val ok = IdentityErase.run(dir, { error("alias delete failed") }, { restWiped = true }, { restarted = true })
        assertFalse(ok); assertFalse(restarted); assertFalse(restWiped); assertFalse(IdentityErase.pending(dir))
    }

    @Test fun the_storage_wipe_never_deletes_the_marker() {
        val dir = tmp(); IdentityErase.begin(dir); java.io.File(dir, "other").writeText("x")
        wipeAppStorageWith({ emptyList() }, { }, listOf(dir))
        assertTrue(IdentityErase.pending(dir)); assertFalse(java.io.File(dir, "other").exists())
    }

    // ---- F2c / F3: what the launch probe proves ----------------------------------------------------

    private fun seedlessOk() = FakePrefs().also {
        it.data["account_bundle_b64"] = "YnVuZGxl"; it.data["account_node_hex"] = "ab".repeat(32); it.data["account_verify_hex"] = "cd".repeat(8)
        it.data["self_sync_key_b64"] = java.util.Base64.getEncoder().encodeToString(ByteArray(32) { 1 })
        it.data["credential_b64"] = "Y3JlZA=="; it.data["roster_wire_b64"] = "cm9zdGVy"; it.data["relays_json"] = "[]"
    }

    @Test fun a_fresh_install_passes_and_the_probe_creates_nothing() {
        val identity = FakePrefs(); val seedless = FakePrefs()
        IdentityProbe.check(identity, seedless, onboarded = false) { error("no seed to load") }
        assertTrue(identity.data.isEmpty() && seedless.data.isEmpty())
        assertEquals(0, identity.applyCount + seedless.applyCount)
    }

    @Test fun an_empty_identity_over_an_onboarded_app_throws_instead_of_letting_a_new_seed_be_minted() {
        val e = assertThrows(IllegalStateException::class.java) { IdentityProbe.check(FakePrefs(), FakePrefs(), onboarded = true) { } }
        assertTrue(e.message!!.contains("missing"))
    }

    @Test fun a_readable_seed_loads_and_a_corrupt_one_throws() {
        val identity = FakePrefs().also { it.data[HavenCore.KEY_SEED] = java.util.Base64.getEncoder().encodeToString(ByteArray(32) { 7 }) }
        var loaded = 0
        IdentityProbe.check(identity, FakePrefs(), onboarded = true) { loaded = it.size }
        assertEquals(32, loaded)
        assertThrows(IllegalStateException::class.java) { IdentityProbe.check(identity, FakePrefs(), onboarded = true) { throw IllegalStateException("bad seed") } }
    }

    @Test fun a_complete_seedless_grant_passes_and_any_missing_field_throws() {
        IdentityProbe.check(FakePrefs(), seedlessOk(), onboarded = true) { error("seedless needs no seed") }
        for (k in listOf("account_node_hex", "account_verify_hex", "self_sync_key_b64", "credential_b64", "roster_wire_b64")) {
            val broken = seedlessOk().also { it.data.remove(k) }
            assertThrows("missing $k", IllegalStateException::class.java) { IdentityProbe.check(FakePrefs(), broken, onboarded = true) { } }
        }
        val badKey = seedlessOk().also { it.data["self_sync_key_b64"] = "AAAA" }
        assertThrows(IllegalStateException::class.java) { IdentityProbe.check(FakePrefs(), badKey, onboarded = true) { } }
    }

    // ---- D1: never mint over onboarded data ---------------------------------------------------------

    @Test fun empty_stores_with_a_surviving_alias_and_an_onboarded_app_do_not_mint() {
        // Stores emptied by a failed erase, key alias still present (so key creation is "allowed"): the mint rule still refuses.
        assertTrue(IdentityPrefsMigration.keysMayBeCreated(listOf(FakePrefs(), FakePrefs())))
        assertThrows(IllegalStateException::class.java) { IdentityProbe.requireMayMint(seedless = false, onboarded = true) }
    }

    @Test fun a_genuine_first_run_and_a_seedless_device_may_proceed() {
        IdentityProbe.requireMayMint(seedless = false, onboarded = false)   // normal onboarding: seed is minted BEFORE onboarded = true
        IdentityProbe.requireMayMint(seedless = true, onboarded = true)     // seedless never mints (loadOrCreate returns early)
    }

    @Test fun a_failed_alias_delete_leaves_the_stores_untouched() {
        val stores = mutableSetOf("a", "a.ks"); val keys = mutableSetOf("aes", "mac")
        assertThrows(IllegalStateException::class.java) {
            IdentityPrefsMigration.eraseWith(listOf("a"), { stores.remove(it) }, { it in stores }, listOf("aes", "mac"),
                { if (it == "mac") error("keystore") else keys.remove(it) }, { it in keys })
        }
        assertEquals("the stores must still be there next to the surviving key", setOf("a", "a.ks"), stores)
    }

    // ---- D2: erase / resume / open never overlap ----------------------------------------------------

    @Test fun open_refuses_and_stays_blocked_while_an_erase_runs() {
        assertTrue(IdentityGate.tryBeginErase())
        try {
            assertFalse("a second erase while one runs is ignored", IdentityGate.tryBeginErase())
            var probed = false
            assertFalse(IdentityGate.open(FakeContext(), markerPending = { error("must not even look") }) { probed = true })
            assertFalse(probed); assertTrue(IdentityGate.blocked)
        } finally { IdentityGate.endErase() }
        assertTrue(IdentityGate.open(FakeContext(), markerPending = { false }) { })
    }

    @Test fun an_open_in_progress_is_serialized_with_an_erase_start() {
        val inResume = java.util.concurrent.CountDownLatch(1); val release = java.util.concurrent.CountDownLatch(1)
        val opener = Thread { IdentityGate.open(FakeContext(), markerPending = { false }) { inResume.countDown(); release.await() } }
        opener.start(); assertTrue(inResume.await(2, java.util.concurrent.TimeUnit.SECONDS))
        var started: Boolean? = null
        val eraser = Thread { started = IdentityGate.tryBeginErase() }
        eraser.start(); eraser.join(300)
        assertTrue("an erase must wait for the resume that holds the lock", eraser.isAlive && started == null)
        release.countDown(); opener.join(2000); eraser.join(2000)
        assertEquals(true, started); IdentityGate.endErase()
    }

    // ---- D3: the marker is kept until the wipe is VERIFIED ------------------------------------------

    @Test fun the_marker_is_kept_when_the_wipe_is_incomplete() {
        val dir = tmp(); IdentityErase.begin(dir)
        assertThrows(IllegalStateException::class.java) { IdentityErase.resume(dir, { }, { }, { false }) }
        assertTrue(IdentityErase.pending(dir))
        assertTrue(IdentityErase.resume(dir, { }, { }, { true }))           // the retry that does finish clears it
        assertFalse(IdentityErase.pending(dir))
    }

    @Test fun verification_ignores_library_prefs_and_files_but_not_haven_data_old() {
        assertTrue(IdentityErase.verifiedEmpty(listOf("com.google.firebase.heartbeat", "WorkManagerPrefs"), listOf("profileInstalled")))
        assertFalse(IdentityErase.verifiedEmpty(listOf("haven.contacts"), emptyList()))
        assertFalse(IdentityErase.verifiedEmpty(emptyList(), listOf("media")))
    }

    // ---- round 3: F1 / F3 -----------------------------------------------------------------------------

    @Test fun a_pending_marker_never_opens_the_gate_and_starts_the_background_resume_instead_of_wiping_inline() {
        var probed = false; var started = 0
        assertFalse(IdentityGate.open(FakeContext(), markerPending = { true }, startResume = { started++ }) { probed = true })
        assertFalse("no probe: it would see 'no seed, not onboarded' and look openable", probed)
        assertEquals(1, started); assertTrue(IdentityGate.blocked); assertFalse(IdentityGate.isVerified)
    }

    @Test fun the_erase_decision_with_a_pending_marker_only_resumes_and_never_probes_or_erases() {
        var probed = 0; var erased = 0; var resumed = 0
        val ok = IdentityGate.eraseFlow({ true }, { resumed++; true }, { probed++ }, { erased++; true })
        assertEquals(IdentityErase.Outcome.ERASED, ok); assertEquals(1, resumed); assertEquals(0, probed); assertEquals(0, erased)
        val failed = IdentityGate.eraseFlow({ true }, { false }, { probed++ }, { erased++; true })
        assertEquals(IdentityErase.Outcome.FAILED, failed); assertEquals(0, probed); assertEquals(0, erased)
    }

    @Test fun an_openable_outcome_with_a_pending_marker_does_not_open_or_verify_the_gate() {
        IdentityGate.markBlocked()
        IdentityGate.applyOutcome(IdentityErase.Outcome.OPENABLE, markerPending = true)
        assertTrue(IdentityGate.blocked); assertFalse(IdentityGate.isVerified)
        IdentityGate.applyOutcome(IdentityErase.Outcome.OPENABLE, markerPending = false)
        assertFalse(IdentityGate.blocked); assertTrue(IdentityGate.isVerified)
        IdentityGate.markBlocked()
    }

    @Test fun the_application_skips_every_init_when_a_resume_is_pending() {
        var started = 0
        assertTrue(IdentityGate.beginResume(true) { started++ }); assertEquals(1, started)
        assertFalse(IdentityGate.beginResume(false) { started++ }); assertEquals(1, started)
        val app = java.io.File(System.getProperty("user.dir")!!.substringBefore("/android") + "/android/app/src/main/java/com/blaineam/haven/HavenApplication.kt").readText()
        val guard = app.indexOf("if (com.blaineam.haven.core.IdentityGate.beginResumeIfPending(this)) return")
        assertTrue(guard > 0 && guard < app.indexOf("CircleLock.init(this)") && guard < app.indexOf("SyncWorker.schedule(this)"))
    }

    // ---- round 3: F4 ----------------------------------------------------------------------------------

    @Test fun ensure_memoizes_retries_a_blocked_gate_at_most_every_30_seconds_and_refuses_while_a_marker_is_pending() {
        IdentityGate.markBlocked()
        var opens = 0
        assertFalse(IdentityGate.ensure(100_000, pending = true) { opens++; true }); assertEquals(0, opens)   // pending marker: never
        assertTrue(IdentityGate.ensure(100_000, pending = false) { opens++; false }.not()); assertEquals(1, opens)
        assertFalse("inside the 30s window: no new attempt", IdentityGate.ensure(120_000, pending = false) { opens++; true }); assertEquals(1, opens)
        assertTrue("after the window it retries and can recover", IdentityGate.ensure(131_000, pending = false) { opens++; IdentityGate.open(FakeContext(), markerPending = { false }) { }; true }); assertEquals(2, opens)
        assertTrue("memoized: no more opens", IdentityGate.ensure(999_999, pending = false) { opens++; true }); assertEquals(2, opens)
        IdentityGate.markBlocked()
    }

    @Test fun ensure_says_no_while_erasing_even_when_verified() {
        IdentityGate.open(FakeContext(), markerPending = { false }) { }       // verified
        assertTrue(IdentityGate.tryBeginErase())
        try { assertFalse(IdentityGate.ensure(1, pending = false) { true }) } finally { IdentityGate.endErase() }
        assertTrue(IdentityGate.ensure(1, pending = false) { false })
        IdentityGate.markBlocked()
    }

    @Test fun start_over_holds_the_erasing_flag_for_phase_one_and_releases_it_on_failure() {
        var ended = 0
        assertTrue(startOverGuarded({ true }, { ended++ }) { true }); assertEquals("success: the process ends, the fresh one owns the flag", 0, ended)
        assertFalse(startOverGuarded({ true }, { ended++ }) { false }); assertEquals(1, ended)
        assertFalse(startOverGuarded({ false }, { ended++ }) { error("must not run") }); assertEquals(1, ended)
        assertEquals(1, ended)
        assertThrows(IllegalStateException::class.java) { startOverGuarded({ true }, { ended++ }) { error("boom") } }; assertEquals(2, ended)
    }

    // ---- round 3: F2 / F5 -----------------------------------------------------------------------------

    @Test fun library_files_in_files_databases_and_no_backup_are_allowed_but_haven_data_is_not() {
        assertTrue(IdentityErase.verifiedEmpty(emptyList(), listOf("profileInstalled", "profileinstaller_profileWrittenFor_lastUpdateTime.dat", "ProfileInstaller.tmp"),
            listOf("androidx.work.workdb", "androidx.work.workdb-wal", "google_app_measurement.db"), listOf(IdentityErase.MARKER, "androidx.work.workdb")))
        assertFalse(IdentityErase.verifiedEmpty(emptyList(), emptyList(), listOf("haven.db"), emptyList()))
        assertFalse(IdentityErase.verifiedEmpty(emptyList(), emptyList(), emptyList(), listOf("something_of_ours.bin")))
        assertFalse(IdentityErase.verifiedEmpty(emptyList(), listOf("node-ticket.txt"), emptyList(), emptyList()))
    }

    @Test fun a_failed_run_never_deletes_a_marker_that_existed_before_it() {
        val dir = tmp(); IdentityErase.begin(dir)                       // an earlier, confirmed erase left this
        assertFalse(IdentityErase.run(dir, { error("alias delete failed") }, { }, { }))
        assertTrue("the earlier erase's marker must survive", IdentityErase.pending(dir))
        val fresh = tmp()
        assertFalse(IdentityErase.run(fresh, { error("x") }, { }, { }))
        assertFalse("a marker this call created is removed again", IdentityErase.pending(fresh))
    }

    // ---- final hardening -------------------------------------------------------------------------------

    @Test fun a_marker_that_cannot_be_removed_makes_finish_throw_instead_of_looping() {
        val dir = tmp()
        // A non-empty directory in the marker's place cannot be deleted with File.delete().
        val m = IdentityErase.markerFile(dir); m.mkdirs(); java.io.File(m, "stuck").writeText("x")
        val e = assertThrows(java.io.IOException::class.java) { IdentityErase.finish(dir) }
        assertTrue(e.message!!.contains("could not be removed"))
        // run()'s own cleanup is wrapped and unaffected
        assertFalse(IdentityErase.run(dir, { error("x") }, { }, { }))
    }

    @Test fun a_resume_whose_marker_cannot_be_removed_fails_and_keeps_the_gate_blocked() {
        val dir = tmp()
        val m = IdentityErase.markerFile(dir); m.mkdirs(); java.io.File(m, "stuck").writeText("x")
        assertThrows(java.io.IOException::class.java) { IdentityErase.resume(dir, { }, { }, { true }) }
    }

    @Test fun firebase_installation_files_are_library_owned() {
        assertTrue(IdentityErase.verifiedEmpty(emptyList(), listOf("PersistedInstallation.abc123.json", "generatefid.lock"), emptyList(), emptyList()))
        assertTrue(IdentityErase.verifiedEmpty(emptyList(), emptyList(), emptyList(), listOf("PersistedInstallation.x.json")))
    }

    @Test fun offenders_report_counts_per_location_and_never_names() {
        val left = IdentityErase.offenders(listOf("haven.contacts", "haven.dm", "other"), listOf("media", "profileInstalled"), listOf("x.db"), listOf(IdentityErase.MARKER, "mine.bin"))
        assertEquals(mapOf("prefs" to 2, "files" to 1, "databases" to 1, "noBackup" to 1), left)
        assertFalse(left.keys.any { it.contains("haven.") })
    }

    @Test fun the_push_wake_call_stack_boot_is_gated_by_the_identity_gate() {
        val src = java.io.File(System.getProperty("user.dir")!!.substringBefore("/android") + "/android/app/src/main/java/com/blaineam/haven/core/CallRuntime.kt").readText()
        val onboarded = src.substring(src.indexOf("override fun onboarded()"), src.indexOf("override fun bootEngine()"))
        assertTrue(onboarded.contains("IdentityGate.ensureOpen(app) &&"))
    }
}

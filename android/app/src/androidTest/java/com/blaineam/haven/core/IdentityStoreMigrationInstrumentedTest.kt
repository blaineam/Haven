package com.blaineam.haven.core

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import androidx.test.core.app.ApplicationProvider
import java.io.File
import java.security.KeyStore
import java.util.UUID
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * REAL Android Keystore + REAL `EncryptedSharedPreferences` (the exact store older builds wrote):
 * seed a legacy identity and a legacy seedless grant, upgrade through [IdentityPrefsMigration.open],
 * and prove the values are byte-identical, nothing is lost on failure, and a lost key never reads as
 * "empty". Uses throwaway store names and Keystore aliases so it never touches the app's real identity.
 */
class IdentityStoreMigrationInstrumentedTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private val id = UUID.randomUUID().toString().take(8)
    private val identity = "t$id.identity"
    private val seedless = "t$id.seedless"
    private val names = listOf(identity, seedless)
    private val master = "t$id.master"
    private val aes = "t$id.aes"
    private val mac = "t$id.mac"
    private val seed = "c2VlZC1ieXRlcy1ub3QtcmVhbC0xMjM0NTY3ODkwMTIzNA=="

    private fun open(name: String): SharedPreferences =
        IdentityPrefsMigration.open(ctx, name, allNames = names, masterKeyAlias = master, aesAlias = aes, macAlias = mac)

    @Suppress("DEPRECATION")
    private fun legacy(name: String): SharedPreferences = EncryptedSharedPreferences.create(
        ctx, name, MasterKey.Builder(ctx, master).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build(),
        EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
        EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
    )

    private fun plain() = ctx.getSharedPreferences("t$id.plain", Context.MODE_PRIVATE)

    private fun legacyFile(name: String) = File(ctx.dataDir, "shared_prefs/$name.xml")
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    @Before fun clean() = wipe()
    @After fun after() = wipe()

    private fun wipe() {
        for (n in names) { ctx.deleteSharedPreferences(n); ctx.deleteSharedPreferences("$n.ks") }
        ctx.deleteSharedPreferences("t$id.plain")
        for (a in listOf(master, aes, mac)) runCatching { ks().deleteEntry(a) }
    }

    @Test fun an_old_install_upgrades_with_seed_and_seedless_grant_byte_identical() {
        legacy(identity).edit().putString("master_seed_b64", seed).commit()
        legacy(seedless).edit()
            .putString("account_bundle_b64", "YnVuZGxl").putString("account_node_hex", "ab".repeat(32))
            .putString("self_sync_key_b64", "a2V5a2V5").putString("relays_json", """["r1","r2"]""").commit()
        assertTrue(legacyFile(identity).exists() && legacyFile(seedless).exists())

        val a = open(seedless)           // SeedlessStore opens first in production
        val b = open(identity)

        assertEquals(seed, b.getString("master_seed_b64", null))
        assertEquals("YnVuZGxl", a.getString("account_bundle_b64", null))
        assertEquals("ab".repeat(32), a.getString("account_node_hex", null))
        assertEquals("a2V5a2V5", a.getString("self_sync_key_b64", null))
        assertEquals("""["r1","r2"]""", a.getString("relays_json", null))
        assertFalse(legacyFile(identity).exists()); assertFalse(legacyFile(seedless).exists())
        assertFalse("legacy master key dropped once both stores are migrated", ks().containsAlias(master))
        // Survives a process-style reopen.
        assertEquals(seed, open(identity).getString("master_seed_b64", null))
    }

    @Test fun an_unreadable_legacy_store_makes_open_throw_and_leaves_everything_untouched() {
        legacy(identity).edit().putString("master_seed_b64", seed).commit()
        val f = legacyFile(identity)
        val before = f.readText()
        // Stand-in for a failed legacy read (Keystore/TEE trouble): the legacy master key is unavailable,
        // so the legacy store cannot be opened. (Corrupting the file on disk would be masked by the
        // in-process SharedPreferences cache.)
        ks().deleteEntry(master)

        assertThrows(IllegalStateException::class.java) { open(identity) }

        assertTrue("legacy store must still be there", f.exists())
        assertEquals(before, f.readText())
        assertFalse("no empty new store may be handed out or populated",
            ctx.getSharedPreferences("$identity.ks", Context.MODE_PRIVATE).all.isNotEmpty())
    }

    @Test fun a_throwaway_value_in_the_new_store_never_replaces_or_deletes_the_real_legacy_seed() {
        legacy(identity).edit().putString("master_seed_b64", seed).commit()
        // Simulate the old bug: a different value already sits in the new store.
        val backing = ctx.getSharedPreferences("$identity.ks", Context.MODE_PRIVATE)
        KeystorePrefs(backing, AndroidKeystoreCipher({ backing.all.isEmpty() }, aes, mac))
            .edit().putString("master_seed_b64", "dGhyb3dhd2F5").commit()

        assertThrows(IllegalStateException::class.java) { open(identity) }

        assertTrue(legacyFile(identity).exists())
        assertEquals(seed, legacy(identity).getString("master_seed_b64", null))
    }

    @Test fun a_lost_aes_or_mac_key_over_existing_data_throws_and_never_reads_as_absent() {
        val backing = ctx.getSharedPreferences("$identity.ks", Context.MODE_PRIVATE)
        fun store() = KeystorePrefs(backing, AndroidKeystoreCipher({ backing.all.isEmpty() }, aes, mac))
        store().edit().putString("master_seed_b64", seed).commit()
        assertEquals(seed, store().getString("master_seed_b64", null))

        ks().deleteEntry(aes)
        assertThrows(Exception::class.java) { store().getString("master_seed_b64", null) }
        assertNull(runCatching { ks().getKey(aes, null) }.getOrNull())      // and it did not mint a new one

        // AES cannot be recreated over existing data; now lose MAC too
        ks().deleteEntry(mac)
        assertThrows(Exception::class.java) { store().contains("master_seed_b64") }
        assertNull(runCatching { ks().getKey(mac, null) }.getOrNull())
    }

    @Test fun an_empty_store_creates_its_keys_and_round_trips_on_the_real_keystore() {
        val backing = ctx.getSharedPreferences("$identity.ks", Context.MODE_PRIVATE)
        val s = KeystorePrefs(backing, AndroidKeystoreCipher({ backing.all.isEmpty() }, aes, mac))
        assertNull(s.getString("master_seed_b64", null))
        s.edit().putString("master_seed_b64", seed).commit()
        assertEquals(seed, s.getString("master_seed_b64", null))
        assertFalse(backing.all.keys.any { "master_seed" in it })
        assertFalse(backing.all.values.any { seed in it.toString() })
    }

    @Test fun corrupted_ciphertext_on_the_real_keystore_throws() {
        val backing = ctx.getSharedPreferences("$identity.ks", Context.MODE_PRIVATE)
        val s = KeystorePrefs(backing, AndroidKeystoreCipher({ backing.all.isEmpty() }, aes, mac))
        s.edit().putString("master_seed_b64", seed).commit()
        val k = backing.all.keys.single()
        val raw = java.util.Base64.getDecoder().decode(backing.getString(k, null))
        raw[raw.size - 1] = (raw[raw.size - 1].toInt() xor 1).toByte()
        backing.edit().putString(k, java.util.Base64.getEncoder().encodeToString(raw)).commit()
        assertThrows(Exception::class.java) { s.getString("master_seed_b64", null) }
    }

    @Test fun a_lost_mac_key_with_a_populated_identity_store_and_empty_seedless_store_throws_and_mints_nothing() {
        // Production order: SeedlessStore (empty for a non-seedless user) is consulted first.
        val identityStore = open(identity)
        identityStore.edit().putString("master_seed_b64", seed).commit()
        val seedlessStore = open(seedless)
        assertEquals(seed, open(identity).getString("master_seed_b64", null))

        ks().deleteEntry(mac)

        assertThrows(Exception::class.java) { seedlessStore.contains("account_bundle_b64") }   // isSeedless()
        assertNull("no MAC key may be minted", runCatching { ks().getKey(mac, null) }.getOrNull())
        assertThrows(Exception::class.java) { open(identity).getString("master_seed_b64", null) }
        assertTrue("nothing was written to either store",
            ctx.getSharedPreferences("$seedless.ks", Context.MODE_PRIVATE).all.isEmpty())
    }

    @Test fun the_launch_gate_reports_blocked_for_a_lost_key_over_data_and_erase_clears_everything() {
        open(identity).edit().putString("master_seed_b64", seed).commit()
        ks().deleteEntry(mac)
        assertFalse(IdentityGate.open(ctx, markerPending = { false }) { open(identity).getString("master_seed_b64", null) })
        assertTrue(IdentityGate.blocked)

        // The recovery screen's erase path, on real files and a real Keystore (throwaway names/aliases).
        IdentityPrefsMigration.eraseWith(
            names, { ctx.deleteSharedPreferences(it) },
            { File(ctx.dataDir, "shared_prefs/$it.xml").exists() },
            listOf(aes, mac, master), { ks().deleteEntry(it) }, { ks().containsAlias(it) },
        )
        assertFalse(legacyFile(identity).exists())
        assertFalse(File(ctx.dataDir, "shared_prefs/$identity.ks.xml").exists())
        assertFalse(ks().containsAlias(aes))
        // After an erase the store is brand new: keys may be created again and it works.
        val fresh = open(identity)
        assertNull(fresh.getString("master_seed_b64", null))
        fresh.edit().putString("master_seed_b64", "bmV3").commit()
        assertEquals("bmV3", open(identity).getString("master_seed_b64", null))
        assertTrue(IdentityGate.open(ctx, markerPending = { false }) { })
    }

    /**
     * Manual emulator check only (does nothing unless `-e destroyRealMacAlias yes` is passed): deletes the REAL
     * app's MAC key so the next launch hits the recovery screen. Destroys the on-device identity — emulators only.
     */
    @Test fun manual_destroy_real_mac_alias_for_the_recovery_screen_check() {
        org.junit.Assume.assumeTrue(androidx.test.platform.app.InstrumentationRegistry.getArguments().getString("destroyRealMacAlias") == "yes")
        ks().deleteEntry(AndroidKeystoreCipher.MAC_ALIAS)
    }

    @Test fun a_seedless_store_with_a_lost_aes_key_fails_the_probe_even_though_the_mac_key_survives() {
        val store = open(seedless)
        store.edit().putString("account_bundle_b64", "YnVuZGxl").putString("account_node_hex", "ab".repeat(32))
            .putString("account_verify_hex", "cd".repeat(8)).putString("self_sync_key_b64", java.util.Base64.getEncoder().encodeToString(ByteArray(32) { 1 }))
            .putString("credential_b64", "Y3JlZA==").putString("roster_wire_b64", "cm9zdGVy").commit()
        IdentityProbe.check(plain(), open(seedless), onboarded = true) { }          // healthy: passes
        ks().deleteEntry(aes)
        assertTrue("isSeedless alone only needs the MAC key, so it still answers true", open(seedless).contains("account_bundle_b64"))
        assertThrows(Exception::class.java) { IdentityProbe.check(plain(), open(seedless), onboarded = true) { } }
    }

    @Test fun the_probe_on_an_empty_real_store_creates_no_file_and_no_seed() {
        val identityStore = open(identity); val seedlessStore = open(seedless)
        IdentityProbe.check(identityStore, seedlessStore, onboarded = false) { }
        assertFalse(File(ctx.dataDir, "shared_prefs/$identity.ks.xml").exists())
        assertFalse(File(ctx.dataDir, "shared_prefs/$seedless.ks.xml").exists())
        assertNull(identityStore.getString("master_seed_b64", null))
    }

    @Test fun the_real_erase_guard_does_not_erase_a_store_that_opens() {
        open(identity).edit().putString("master_seed_b64", seed).commit()
        var erased = false
        val out = IdentityErase.guarded(probe = { open(identity).getString("master_seed_b64", null)!! }, sleep = {}) { erased = true; true }
        assertEquals(IdentityErase.Outcome.OPENABLE, out); assertFalse(erased)
        assertEquals(seed, open(identity).getString("master_seed_b64", null))
    }

    @Test fun a_real_erase_killed_after_the_keys_are_gone_blocks_instead_of_opening_empty() {
        open(identity).edit().putString("master_seed_b64", seed).commit()
        // Phase 1 only (keys first), then the "process dies": files still there.
        ks().deleteEntry(aes); ks().deleteEntry(mac)
        assertThrows(Exception::class.java) { open(identity).getString("master_seed_b64", null) }
        assertThrows(Exception::class.java) { open(seedless).contains("account_bundle_b64").also { open(identity) } ; open(identity).contains("x") }
        assertNull("no key was minted over the data", runCatching { ks().getKey(mac, null) }.getOrNull())
    }

    @Test fun a_precreated_marker_blocks_the_real_gate_and_starts_the_resume_but_never_opens_or_wipes_inline() {
        val dir = ctx.noBackupFilesDir
        val had = IdentityErase.pending(dir)
        org.junit.Assume.assumeFalse("the app's own marker is present", had)
        IdentityErase.begin(dir)
        try {
            var started = 0; var probed = false
            // startResume is injected: the real one would erase this app's data.
            assertFalse(IdentityGate.open(ctx, startResume = { started++ }) { probed = true })
            assertEquals(1, started); assertFalse("must not probe while a marker is pending", probed)
            assertTrue(IdentityGate.blocked)
            assertFalse("a pending marker keeps the gate closed for background starts too", IdentityGate.ensureOpen(ctx))
        } finally { IdentityErase.finish(dir); IdentityGate.markBlocked(); IdentityGate.open(ctx, markerPending = { false }) { } }
    }
}

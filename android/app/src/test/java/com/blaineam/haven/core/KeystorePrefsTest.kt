package com.blaineam.haven.core

import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** Software stand-in for the Keystore cipher, same construction (HMAC name tags, AES-GCM bound to the tag). */
private class SoftCipher(private val aes: ByteArray = ByteArray(32) { it.toByte() }) : ValueCipher {
    private val mac = ByteArray(32) { (it * 7).toByte() }
    override fun tag(name: String): String {
        val m = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(mac, "HmacSHA256")) }
        return m.doFinal(name.toByteArray()).joinToString("") { "%02x".format(it) }
    }
    override fun seal(tag: String, plain: ByteArray): ByteArray {
        val iv = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aes, "AES"), GCMParameterSpec(128, iv))
        c.updateAAD(tag.toByteArray())
        return iv + c.doFinal(plain)
    }
    override fun open(tag: String, sealed: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(aes, "AES"), GCMParameterSpec(128, sealed, 0, 12))
        c.updateAAD(tag.toByteArray())
        return c.doFinal(sealed, 12, sealed.size - 12)
    }
}

class KeystorePrefsTest {
    private val seed = "c2VlZC1ieXRlcy1ub3QtcmVhbA=="

    @Test fun values_round_trip_and_nothing_readable_lands_on_disk() {
        val backing = FakePrefs()
        val p = KeystorePrefs(backing, SoftCipher())
        p.edit().putString("master_seed_b64", seed).commit()
        assertEquals(seed, p.getString("master_seed_b64", null))
        assertTrue(p.contains("master_seed_b64"))
        // Neither the name nor the value appears in the backing file.
        assertFalse(backing.data.keys.any { "master_seed" in it })
        assertFalse(backing.data.values.any { seed in it.toString() })
    }

    @Test fun an_absent_name_returns_the_default_and_a_new_store_with_the_same_key_reads_it() {
        val backing = FakePrefs()
        val c = SoftCipher()
        KeystorePrefs(backing, c).edit().putString("k", "v").apply()
        val again = KeystorePrefs(backing, c)
        assertEquals("v", again.getString("k", null))
        assertNull(again.getString("missing", null))
        assertEquals("d", again.getString("missing", "d"))
        assertFalse(again.contains("missing"))
    }

    @Test fun remove_clear_and_null_put_erase() {
        val p = KeystorePrefs(FakePrefs(), SoftCipher())
        p.edit().putString("a", "1").putString("b", "2").putString("c", "3").commit()
        p.edit().remove("a").commit()
        assertFalse(p.contains("a"))
        p.edit().putString("b", null).commit()
        assertFalse(p.contains("b"))
        p.edit().clear().commit()
        assertFalse(p.contains("c"))
    }

    @Test fun a_value_that_cannot_be_opened_throws_instead_of_reading_as_absent() {
        val backing = FakePrefs()
        KeystorePrefs(backing, SoftCipher()).edit().putString("k", "v").commit()
        val wrongKey = KeystorePrefs(backing, SoftCipher(ByteArray(32) { 9 }))
        // Same tag key, different AES key: the entry exists, so this must be a loud failure.
        assertTrue(wrongKey.contains("k"))
        assertThrows(Exception::class.java) { wrongKey.getString("k", null) }
    }

    @Test fun a_sealed_value_moved_to_another_name_does_not_open() {
        val backing = FakePrefs()
        val c = SoftCipher()
        val p = KeystorePrefs(backing, c)
        p.edit().putString("a", "secret").commit()
        backing.data[c.tag("b")] = backing.data[c.tag("a")]
        assertThrows(Exception::class.java) { p.getString("b", null) }
    }

    @Test fun same_value_seals_differently_each_time() {
        val b1 = FakePrefs(); val b2 = FakePrefs()
        val c = SoftCipher()
        KeystorePrefs(b1, c).edit().putString("k", "v").commit()
        KeystorePrefs(b2, c).edit().putString("k", "v").commit()
        assertNotEquals(b1.data.values.single(), b2.data.values.single())
    }

    @Test fun non_string_operations_are_refused_rather_than_stored_in_the_clear() {
        val p = KeystorePrefs(FakePrefs(), SoftCipher())
        assertThrows(UnsupportedOperationException::class.java) { p.edit().putInt("n", 1) }
        assertThrows(UnsupportedOperationException::class.java) { p.getBoolean("b", false) }
        assertThrows(UnsupportedOperationException::class.java) { p.all }
    }

    // ---- legacy migration -------------------------------------------------------------------

    @Test fun migration_copies_verifies_then_deletes_the_legacy_store() {
        val legacy = FakePrefs().also { it.data["master_seed_b64"] = seed; it.data["x"] = "y" }
        val target = KeystorePrefs(FakePrefs(), SoftCipher())
        var deleted = false
        assertTrue(IdentityPrefsMigration.migrate({ legacy }, target) { deleted = true })
        assertEquals(seed, target.getString("master_seed_b64", null))
        assertEquals("y", target.getString("x", null))
        assertTrue(deleted)
    }

    @Test fun migration_never_overwrites_a_value_the_new_store_already_has() {
        val legacy = FakePrefs().also { it.data["master_seed_b64"] = "old" }
        val target = KeystorePrefs(FakePrefs(), SoftCipher())
        target.edit().putString("master_seed_b64", "newer").commit()
        assertTrue(IdentityPrefsMigration.migrate({ legacy }, target) {})
        assertEquals("newer", target.getString("master_seed_b64", null))
    }

    @Test fun an_unreadable_legacy_store_is_kept_untouched() {
        var deleted = false
        val ok = IdentityPrefsMigration.migrate({ throw IllegalStateException("keystore locked") },
            KeystorePrefs(FakePrefs(), SoftCipher())) { deleted = true }
        assertFalse(ok); assertFalse(deleted)
    }

    @Test fun a_non_string_legacy_value_keeps_the_legacy_store() {
        val legacy = FakePrefs().also { it.data["n"] = 3 }
        var deleted = false
        assertFalse(IdentityPrefsMigration.migrate({ legacy }, KeystorePrefs(FakePrefs(), SoftCipher())) { deleted = true })
        assertFalse(deleted)
    }

    @Test fun a_failed_write_keeps_the_legacy_store() {
        val legacy = FakePrefs().also { it.data["k"] = "v" }
        val failing = object : android.content.SharedPreferences by FakePrefs() {
            override fun edit(): android.content.SharedPreferences.Editor = object : android.content.SharedPreferences.Editor by FakePrefs().edit() {
                override fun commit(): Boolean = false
            }
        }
        var deleted = false
        assertFalse(IdentityPrefsMigration.migrate({ legacy }, failing) { deleted = true })
        assertFalse(deleted)
    }

    @Test fun running_the_migration_twice_is_harmless() {
        val legacy = FakePrefs().also { it.data["k"] = "v" }
        val target = KeystorePrefs(FakePrefs(), SoftCipher())
        IdentityPrefsMigration.migrate({ legacy }, target) {}
        assertTrue(IdentityPrefsMigration.migrate({ legacy }, target) {})
        assertEquals("v", target.getString("k", null))
    }
}

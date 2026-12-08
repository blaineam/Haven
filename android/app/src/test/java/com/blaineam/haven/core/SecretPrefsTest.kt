package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class SecretPrefsTest {
    private val soft = object : ValueCipher {
        private val k = ByteArray(32) { 3 }
        override fun tag(name: String) = name
        override fun seal(tag: String, plain: ByteArray): ByteArray {
            val iv = ByteArray(12) { 1 }
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, iv)); c.updateAAD(tag.toByteArray())
            return iv + c.doFinal(plain)
        }
        override fun open(tag: String, sealed: ByteArray): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(tag.toByteArray())
            return c.doFinal(sealed, 12, sealed.size - 12)
        }
    }
    private lateinit var saved: (String, android.content.SharedPreferences) -> ValueCipher

    @Before fun setUp() { saved = SecretPrefs.cipherFactory; SecretPrefs.cipherFactory = { _, _ -> soft } }
    @After fun tearDown() { SecretPrefs.cipherFactory = saved }

    @Test fun a_written_secret_is_not_in_the_file_in_the_clear() {
        val p = FakePrefs()
        assertTrue(SecretPrefs.put(p, "t", "turnPass", "hunter2-secret"))
        assertEquals("hunter2-secret", SecretPrefs.get(p, "t", "turnPass"))
        assertFalse(p.data.values.any { it is String && it.contains("hunter2") })
        assertFalse(p.data.containsKey("turnPass"))
    }

    @Test fun an_old_plaintext_value_still_reads_and_migrates() {
        val p = FakePrefs().apply { data["turnPass"] = "old" }
        assertEquals("old", SecretPrefs.get(p, "t", "turnPass"))
        SecretPrefs.migrate(p, "t", "turnPass")
        assertFalse(p.data.containsKey("turnPass"))
        assertEquals("old", SecretPrefs.get(p, "t", "turnPass"))
        assertNull(SecretPrefs.get(p, "t", "other"))
    }
}

package com.blaineam.haven.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

private class SlotCipher : ValueCipher {
    var broken = false
    private val k = ByteArray(32) { 5 }
    override fun tag(name: String) = name
    override fun seal(tag: String, plain: ByteArray): ByteArray {
        if (broken) throw IllegalStateException("keystore unavailable")
        val iv = ByteArray(12) { 2 }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, iv)); c.updateAAD(tag.toByteArray())
        return iv + c.doFinal(plain)
    }
    override fun open(tag: String, sealed: ByteArray): ByteArray {
        if (broken) throw IllegalStateException("keystore unavailable")
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(tag.toByteArray())
        return c.doFinal(sealed, 12, sealed.size - 12)
    }
}

/** The self-sync rotated key at rest: legacy plaintext migrates under the Keystore seal without loss. */
class SealedPrefSlotTest {
    private val key = ByteArray(32) { (it + 1).toByte() }
    private val b64 = Base64.getEncoder().encodeToString(key)

    @Test fun legacyPlaintextIsSealedVerifiedAndOnlyThenRemoved() {
        val p = FakePrefs().apply { data["key"] = b64 }
        val slot = SealedPrefSlot(p, "key", "key.sealed", SlotCipher())
        assertTrue(slot.migrate())
        assertFalse(p.data.containsKey("key"))
        assertTrue(p.data.containsKey("key.sealed"))
        assertFalse("the sealed entry is not the key", (p.data["key.sealed"] as String).contains(b64))
        assertArrayEquals(key, slot.read())
    }

    @Test fun withoutTheKeystoreThePlaintextStays() {
        val c = SlotCipher().apply { broken = true }
        val p = FakePrefs().apply { data["key"] = b64 }
        val slot = SealedPrefSlot(p, "key", "key.sealed", c)
        assertFalse(slot.migrate())
        assertTrue(p.data.containsKey("key")); assertFalse(p.data.containsKey("key.sealed"))
        assertArrayEquals(key, slot.read())
        slot.write(ByteArray(32) { 7 })   // still writable as before sealing existed
        assertArrayEquals(ByteArray(32) { 7 }, slot.read())
    }

    @Test fun aSealedValueThatCannotOpenReadsAsAbsentAndIsNeverOverwrittenWithPlaintext() {
        val c = SlotCipher()
        val p = FakePrefs()
        val slot = SealedPrefSlot(p, "key", "key.sealed", c)
        slot.write(key)
        c.broken = true
        assertNull(slot.read())
        try { slot.write(ByteArray(32)); throw AssertionError("expected refusal") } catch (_: IllegalStateException) {}
        assertFalse(p.data.containsKey("key"))
        c.broken = false
        assertArrayEquals(key, slot.read())
    }

    @Test fun anInterruptedMigrationFinishesWithTheSealedCopy() {
        val c = SlotCipher()
        val p = FakePrefs()
        SealedPrefSlot(p, "key", "key.sealed", c).write(key)
        p.data["key"] = Base64.getEncoder().encodeToString(ByteArray(32))   // stale plaintext left behind
        val slot = SealedPrefSlot(p, "key", "key.sealed", c)
        assertFalse(slot.migrate())
        assertFalse(p.data.containsKey("key"))
        assertArrayEquals(key, slot.read())
    }
}

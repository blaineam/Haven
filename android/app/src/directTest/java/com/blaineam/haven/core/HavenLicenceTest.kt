package com.blaineam.haven.core

import java.util.Base64
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HavenLicenceTest {
    private val enc = Base64.getUrlEncoder().withoutPadding()
    private val sk = Ed25519PrivateKeyParameters(ByteArray(32) { it.toByte() }, 0)
    private val other = Ed25519PrivateKeyParameters(ByteArray(32) { (it + 9).toByte() }, 0)
    private val pub = listOf(sk.generatePublicKey().encoded)
    private val now = 1_800_000_000L

    private fun mint(key: Ed25519PrivateKeyParameters = sk, p: String = HavenLicence.APP, f: String = "\"plus\"", exp: Long = now + 1000,
                     a: String = "acct_1", extra: String = ""): String {
        val claims = """{"v":1,"id":"lic_1","p":"$p","f":[$f],"a":"$a","iat":$now,"exp":$exp,"h":"j***@example.com"$extra}"""
        val head = "HVL1.${enc.encodeToString(claims.toByteArray())}"
        val sig = Ed25519Signer().apply { init(true, key); update(head.toByteArray(), 0, head.length) }.generateSignature()
        return "$head.${enc.encodeToString(sig)}"
    }

    @Test fun validLicenceUnlocks() {
        val r = HavenLicence.verify(mint(), pub, now)
        assertTrue(r is LicenceResult.Active && r.unlocked)
        assertEquals("j***@example.com", (r as LicenceResult.Active).claims.holder)
    }
    @Test fun neverExpiringLicenceUnlocks() = assertTrue(HavenLicence.verify(mint(exp = 0), pub, now + 10_000_000).unlocked)
    @Test fun graceThenExpired() {
        val t = mint(exp = now)
        assertTrue(HavenLicence.verify(t, pub, now + 3600).let { it is LicenceResult.Grace && it.unlocked })
        assertEquals(LicenceResult.Invalid(LicenceReason.EXPIRED), HavenLicence.verify(t, pub, now + HavenLicence.GRACE_SECONDS))
    }
    @Test fun wrongKeyTamperedAndForeignProductAreRefused() {
        assertEquals(LicenceResult.Invalid(LicenceReason.SIGNATURE), HavenLicence.verify(mint(key = other), pub, now))
        val parts = mint().split('.')
        val forged = enc.encodeToString(String(Base64.getUrlDecoder().decode(parts[1])).replace("lic_1", "lic_2").toByteArray())
        assertEquals(LicenceResult.Invalid(LicenceReason.SIGNATURE), HavenLicence.verify("HVL1.$forged.${parts[2]}", pub, now))
        assertEquals(LicenceResult.Invalid(LicenceReason.PRODUCT), HavenLicence.verify(mint(p = "shoutfetti-android"), pub, now))
        assertEquals(LicenceResult.Invalid(LicenceReason.FEATURE), HavenLicence.verify(mint(f = "\"member\""), pub, now))
        assertEquals(LicenceResult.Invalid(LicenceReason.MALFORMED), HavenLicence.verify(mint(a = ""), pub, now))
    }
    private fun list(iat: Long, vararg ids: String, key: Ed25519PrivateKeyParameters = sk, prefix: String = "HVLR1"): String {
        val body = """{"iat":$iat,"ids":[${ids.joinToString(",") { "\"$it\"" }}]}"""
        val head = "$prefix.${enc.encodeToString(body.toByteArray())}"
        val sig = Ed25519Signer().apply { init(true, key); update(head.toByteArray(), 0, head.length) }.generateSignature()
        return "$head.${enc.encodeToString(sig)}"
    }
    @Test fun aWithdrawnLicenceStopsUnlocking() {
        val gone = HavenLicence.revocations(list(7, "lic_0", "lic_1"), pub)!!
        assertEquals(HavenRevocations(7, setOf("lic_0", "lic_1")), gone)
        for (exp in listOf(0L, now + 1000, now - 1000)) {
            assertEquals(LicenceResult.Invalid(LicenceReason.REVOKED), HavenLicence.verify(mint(exp = exp), pub, now, gone.ids))
        }
        assertTrue(HavenLicence.verify(mint(exp = 0), pub, now, setOf("lic_other")).unlocked)
    }
    @Test fun onlyASignedListIsRead() {
        val l = list(7, "lic_1")
        assertEquals(0, HavenLicence.revocations(list(8), pub)!!.ids.size)
        assertNull(HavenLicence.revocations(list(7, "lic_1", key = other), pub))
        assertNull(HavenLicence.revocations(l, emptyList()))
        for (bad in listOf("", "HVLR1", "$l.x", l.dropLast(4), mint(), list(7, "lic_1", prefix = "HVL1"))) {
            assertNull(bad, HavenLicence.revocations(bad, pub))
        }
    }
    @Test fun noKeysTrustsNothing() = assertFalse(HavenLicence.verify(mint(), emptyList(), now).unlocked)
    @Test fun malformedShapesAreRefused() {
        val t = mint()
        for (bad in listOf("", "HVL1", t.replaceFirst("HVL1", "SFL1"), "$t.x", t + "=", " " + t.replace('.', ' '))) {
            assertFalse(bad, HavenLicence.verify(bad, pub, now).unlocked)
        }
        assertTrue(HavenLicence.verify("  $t \n", pub, now).unlocked)   // whole-token whitespace is trimmed
    }
    @Test fun keyParsingFailsClosed() {
        val k = enc.encodeToString(pub[0])
        assertEquals(1, HavenLicence.parseKeys(k).size)
        assertEquals(0, HavenLicence.parseKeys("").size)
        assertEquals(0, HavenLicence.parseKeys("REPLACE_ME").size)
        assertEquals(1, HavenLicence.parseKeys("junk,$k").size)
    }
}

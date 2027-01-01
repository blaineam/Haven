package com.blaineam.haven.core

import java.util.Base64
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/**
 * Verification-only client for the Licensing service's licence format v1 (Licensing/docs/LICENCE-FORMAT.md):
 * `HVL1.<base64url claims>.<base64url Ed25519 signature>`. Pure: no Android, no network, never signs.
 * Mirrors Licensing/clients/kotlin (the shared vectors in directTest/resources run through [verify]).
 * Direct distribution only; the Play build does not contain this file.
 */
data class HavenLicenceClaims(
    val id: String, val product: String, val features: Set<String>, val account: String,
    val issued: Long, val expires: Long, val holder: String,
)

enum class LicenceReason { MALFORMED, SIGNATURE, PRODUCT, FEATURE, REVOKED, EXPIRED }

sealed interface LicenceResult {
    data class Active(val claims: HavenLicenceClaims) : LicenceResult
    data class Grace(val claims: HavenLicenceClaims, val graceEndsAt: Long) : LicenceResult
    data class Invalid(val reason: LicenceReason) : LicenceResult
    val unlocked: Boolean get() = this is Active || this is Grace
    /** What the licence says, while it unlocks. */
    val claimsOrNull: HavenLicenceClaims? get() = when (this) { is Active -> claims; is Grace -> claims; is Invalid -> null }
}

/** The service's signed list of withdrawn licences. Only a newer one replaces an older one. */
data class HavenRevocations(val issued: Long, val ids: Set<String>)

object HavenLicence {
    const val PREFIX = "HVL1"
    private const val LIST_PREFIX = "HVLR1"
    const val APP = "haven-android"
    const val FEATURE = "plus"
    const val GRACE_SECONDS = 7L * 24 * 3600

    fun verify(token: String, keys: List<ByteArray>, nowSeconds: Long, revoked: Set<String> = emptySet()): LicenceResult {
        val parts = token.trim().split('.')
        if (parts.size != 3 || parts[0] != PREFIX) return LicenceResult.Invalid(LicenceReason.MALFORMED)
        val sig = strictB64(parts[2])?.takeIf { it.size == 64 } ?: return LicenceResult.Invalid(LicenceReason.MALFORMED)
        if (!signedByAny(keys, parts, sig)) return LicenceResult.Invalid(LicenceReason.SIGNATURE)
        val c = parse(parts[1]) ?: return LicenceResult.Invalid(LicenceReason.MALFORMED)
        if (c.product != APP) return LicenceResult.Invalid(LicenceReason.PRODUCT)
        if (FEATURE !in c.features) return LicenceResult.Invalid(LicenceReason.FEATURE)
        if (c.id in revoked) return LicenceResult.Invalid(LicenceReason.REVOKED)
        if (c.expires == 0L || nowSeconds < c.expires) return LicenceResult.Active(c)
        val end = c.expires + GRACE_SECONDS
        return if (nowSeconds < end) LicenceResult.Grace(c, end) else LicenceResult.Invalid(LicenceReason.EXPIRED)
    }

    /** The list in [text], `HVLR1.<base64url {"iat":..,"ids":[..]}>.<base64url signature>`, if one of [keys] signed it. */
    fun revocations(text: String, keys: List<ByteArray>): HavenRevocations? {
        val parts = text.trim().split('.')
        if (parts.size != 3 || parts[0] != LIST_PREFIX) return null
        val sig = strictB64(parts[2])?.takeIf { it.size == 64 } ?: return null
        if (!signedByAny(keys, parts, sig)) return null
        return try {
            val o = JSONObject(String(strictB64(parts[1]) ?: return null, Charsets.UTF_8))
            val ids = o.getJSONArray("ids")
            HavenRevocations(o.getLong("iat"), (0 until ids.length()).map { ids.getString(it) }.toSet())
        } catch (_: JSONException) { null }
    }

    private fun signedByAny(keys: List<ByteArray>, parts: List<String>, sig: ByteArray): Boolean {
        val msg = "${parts[0]}.${parts[1]}".toByteArray(Charsets.US_ASCII)
        return keys.any { it.size == 32 && verifies(it, msg, sig) }
    }

    /** Public keys from the build (base64url, comma separated). Empty or malformed entries are dropped: fail closed. */
    fun parseKeys(csv: String): List<ByteArray> =
        csv.split(',').mapNotNull { strictB64(it.trim())?.takeIf { k -> k.size == 32 } }

    /** Strict unpadded base64url: only the canonical encoding decodes (no padding, whitespace or trailing bits). */
    internal fun strictB64(s: String): ByteArray? {
        if (s.isEmpty() || !s.all { it.isLetterOrDigit() && it.code < 128 || it == '-' || it == '_' }) return null
        val raw = try { Base64.getUrlDecoder().decode(s) } catch (_: IllegalArgumentException) { return null }
        return if (Base64.getUrlEncoder().withoutPadding().encodeToString(raw) == s) raw else null
    }

    private fun verifies(key: ByteArray, msg: ByteArray, sig: ByteArray): Boolean = try {
        Ed25519Signer().apply { init(false, Ed25519PublicKeyParameters(key, 0)); update(msg, 0, msg.size) }.verifySignature(sig)
    } catch (_: RuntimeException) { false }

    private fun parse(b64: String): HavenLicenceClaims? {
        val raw = strictB64(b64) ?: return null
        return try {
            val o = JSONObject(String(raw, Charsets.UTF_8))
            if (o.optInt("v") != 1) return null
            val id = o.optString("id"); val account = o.optString("a")
            if (id.isEmpty() || account.isEmpty()) return null
            val f = o.optJSONArray("f") ?: JSONArray()
            HavenLicenceClaims(id, o.optString("p"), (0 until f.length()).map { f.getString(it) }.toSet(), account,
                o.optLong("iat"), o.optLong("exp", 0L), o.optString("h"))
        } catch (_: JSONException) { null }
    }
}

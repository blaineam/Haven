package com.blaineam.haven.core

import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * The legacy "link a device that holds this identity" rail (frames 24 / 25), pure and testable.
 *
 * A request is bound to the account seed: only a device that already holds the seed can make the MAC,
 * so a stranger's request is dropped before it is even queued. The receiving device then acts on it
 * only inside a link session the person opened, and only after they confirm it. Same bytes as the
 * Rust engine (`legacy_link_mac`): HMAC-SHA256 under `HMAC-SHA256(salt "haven-legacy-link-v1", seed)`
 * over `ts(8, BE) || len(4, BE) || bundle || len(4, BE) || name || len(4, BE) || hex`.
 */
object LegacyLink {
    /** How long a link session, and a request made for it, stays valid (seconds). */
    const val TTL_SECS = 600L
    private const val MAX_FUTURE_SECS = 60L
    private const val MAX_NAME_BYTES = 128
    const val MAX_PENDING = 8
    private val SALT = "haven-legacy-link-v1".toByteArray(Charsets.UTF_8)

    private fun hmac(key: ByteArray, data: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key, "HmacSHA256")) }.doFinal(data)

    fun mac(seed: ByteArray, ts: Long, bundle: ByteArray, name: ByteArray, hex: ByteArray): ByteArray {
        val key = hmac(SALT, seed)
        val out = java.io.ByteArrayOutputStream()
        out.write(java.nio.ByteBuffer.allocate(8).putLong(ts).array())
        for (part in listOf(bundle, name, hex)) {
            out.write(java.nio.ByteBuffer.allocate(4).putInt(part.size).array())
            out.write(part)
        }
        return hmac(key, out.toByteArray())
    }

    /** The frame-24 body: `lp(bundle) lp(name) lp(hex) lp(ts) lp(mac)`. */
    fun buildRequest(seed: ByteArray, now: Long, bundle: ByteArray, name: String, hex: String): ByteArray {
        val nameB = name.toByteArray(Charsets.UTF_8)
        val hexB = hex.toByteArray(Charsets.UTF_8)
        val out = ArrayList<Byte>()
        Wire.lpAppend(out, bundle)
        Wire.lpAppend(out, nameB)
        Wire.lpAppend(out, hexB)
        Wire.lpAppend(out, java.nio.ByteBuffer.allocate(8).putLong(now).array())
        Wire.lpAppend(out, mac(seed, now, bundle, nameB, hexB))
        return out.toByteArray()
    }

    class Request(val bundle: ByteArray, val deviceHex: String, val name: String)

    /**
     * The request in [payload], or null when it is not a fresh, seed-bound request for a device other
     * than [myDeviceHex]. Old three-field requests (no timestamp, no MAC) are refused. [nodeHexOf] names
     * the device a bundle belongs to; the request's id must be that one.
     */
    fun verify(
        payload: ByteArray, seed: ByteArray, now: Long, myDeviceHex: String, nodeHexOf: (ByteArray) -> String,
    ): Request? {
        val r = Wire.Reader(payload)
        val bundle = r.lp() ?: return null
        val nameB = r.lp() ?: return null
        val hexB = r.lp() ?: return null
        val tsB = r.lp() ?: return null
        val macB = r.lp() ?: return null
        if (tsB.size != 8) return null
        val ts = java.nio.ByteBuffer.wrap(tsB).long
        if (now - ts > TTL_SECS || ts > now + MAX_FUTURE_SECS) return null
        if (!java.security.MessageDigest.isEqual(mac(seed, ts, bundle, nameB, hexB), macB)) return null
        if (nameB.size > MAX_NAME_BYTES) return null
        val hex = hexB.toString(Charsets.UTF_8)
        val name = nameB.toString(Charsets.UTF_8)
        if (hex.isEmpty() || hex == myDeviceHex || !nodeHexOf(bundle).equals(hex, ignoreCase = true)) return null
        return Request(bundle, hex, name)
    }

    /** The frame-25 body is acceptable only if it answers a request made within the TTL. */
    fun grantWasAskedFor(askedAt: Long, now: Long): Boolean = askedAt != 0L && now - askedAt <= TTL_SECS
}

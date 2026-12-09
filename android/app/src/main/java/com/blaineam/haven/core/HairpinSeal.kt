package com.blaineam.haven.core

import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * End-to-end sealing of call media that rides the relay's `/webrtc/hairpin` WebSocket, so the relay
 * (and anything that terminates TLS in front of it) sees ciphertext only. Wire-compatible with Apple's
 * `HairpinMediaCrypto` and the desktop's `hairpin-seal.js`; one shared known-answer vector pins all three.
 *
 *  - Each side sends 32 random bytes inside its SDP offer or answer (`hk`, base64). Those frames are
 *    already sealed and signed per recipient, so the relay never sees them.
 *  - Key per direction = HKDF-SHA256(ikm = half of the smaller node id ‖ half of the larger,
 *    salt = session id, info = `haven-hairpin-media-v1|<sender>|<receiver>`), used with AES-256-GCM.
 *  - Frame = 7-byte header ‖ 8-byte big-endian counter ‖ ciphertext ‖ 16-byte tag; nonce = 4 zero bytes ‖
 *    counter; header and counter are authenticated. A counter that does not rise is dropped.
 */
object HairpinSeal {
    const val HALF_BYTES = 32
    private const val COUNTER_BYTES = 8
    private const val TAG_BYTES = 16
    private const val INFO_PREFIX = "haven-hairpin-media-v1"
    private val rng = SecureRandom()

    fun randomHalf(): ByteArray = ByteArray(HALF_BYTES).also { rng.nextBytes(it) }

    fun validHalf(d: ByteArray?): ByteArray? = d?.takeIf { it.size == HALF_BYTES }

    private fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray {
        val m = Mac.getInstance("HmacSHA256")
        m.init(SecretKeySpec(if (key.isEmpty()) ByteArray(32) else key, "HmacSHA256"))
        parts.forEach { m.update(it) }
        return m.doFinal()
    }

    /** The key for frames travelling from [sender] to [receiver] (HKDF-SHA256, one 32-byte block). */
    fun key(
        sender: String, receiver: String, sessionId: String,
        myHex: String, myHalf: ByteArray, peerHex: String, peerHalf: ByteArray,
    ): ByteArray {
        val ikm = if (myHex < peerHex) myHalf + peerHalf else peerHalf + myHalf
        val prk = hmac(sessionId.toByteArray(Charsets.UTF_8), ikm)
        return hmac(prk, "$INFO_PREFIX|$sender|$receiver".toByteArray(Charsets.UTF_8), byteArrayOf(1))
    }

    private fun counterBytes(c: Long): ByteArray = ByteArray(COUNTER_BYTES) { ((c ushr (56 - 8 * it)) and 0xFF).toByte() }

    private fun cipher(mode: Int, key: ByteArray, counter: ByteArray): Cipher {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, ByteArray(4) + counter))
        return c
    }

    /** Seals frames to one peer. */
    class Sealer(private val key: ByteArray) {
        private var counter = 0L

        /** [header] is the plain 7-byte frame header; returns the wire frame. */
        @Synchronized
        fun seal(header: ByteArray, payload: ByteArray): ByteArray {
            counter += 1
            val ctr = counterBytes(counter)
            val aad = header + ctr
            val c = cipher(Cipher.ENCRYPT_MODE, key, ctr)
            c.updateAAD(aad)
            return aad + c.doFinal(payload)
        }
    }

    /** Opens frames from one peer; a frame that is short, altered, forged or replayed gives null. */
    class Opener(private val key: ByteArray) {
        private var highest = 0L

        /** Returns (header, payload). */
        @Synchronized
        fun open(frame: ByteArray, headerBytes: Int = HairpinFrame.HEADER_BYTES): Pair<ByteArray, ByteArray>? {
            if (frame.size < headerBytes + COUNTER_BYTES + TAG_BYTES) return null
            val ctr = frame.copyOfRange(headerBytes, headerBytes + COUNTER_BYTES)
            val counter = ctr.fold(0L) { acc, b -> (acc shl 8) or (b.toLong() and 0xFF) }
            if (counter <= 0L || counter <= highest) return null
            val plain = runCatching {
                val c = cipher(Cipher.DECRYPT_MODE, key, ctr)
                c.updateAAD(frame, 0, headerBytes + COUNTER_BYTES)
                c.doFinal(frame, headerBytes + COUNTER_BYTES, frame.size - headerBytes - COUNTER_BYTES)
            }.getOrNull() ?: return null
            highest = counter
            return frame.copyOfRange(0, headerBytes) to plain
        }
    }

    /**
     * Sealer and opener state per remote peer, for the whole call (not per relay socket and not per
     * activation). The far side's counter check carries on across a relay/direct switch and a socket
     * re-open, so ours must keep counting: a restart at counter 1 under the same key would reuse an
     * AES-GCM nonce. State is rebuilt only when the key itself changes (new halves or session), which
     * is a new key and so a safe fresh counter. Cleared only when the call ends.
     */
    class KeyStore {
        private val sealers = java.util.concurrent.ConcurrentHashMap<String, Sealer>()
        private val openers = java.util.concurrent.ConcurrentHashMap<String, Opener>()
        private val identity = java.util.concurrent.ConcurrentHashMap<String, String>()

        fun sealer(remote: String): Sealer? = sealers[remote]
        fun opener(remote: String): Opener? = openers[remote]

        /** True if existing state was kept (same session and halves), false if it was (re)built. */
        @Synchronized
        fun install(remote: String, sessionId: String, me: String, myHalf: ByteArray, peerHalf: ByteArray): Boolean {
            val id = sessionId + "|" + (myHalf + peerHalf).joinToString("") { "%02x".format(it) }
            if (sealers.containsKey(remote) && openers.containsKey(remote) && identity[remote] == id) return true
            sealers[remote] = Sealer(key(me, remote, sessionId, me, myHalf, remote, peerHalf))
            openers[remote] = Opener(key(remote, me, sessionId, me, myHalf, remote, peerHalf))
            identity[remote] = id
            return false
        }

        @Synchronized
        fun clear() { sealers.clear(); openers.clear(); identity.clear() }
    }
}

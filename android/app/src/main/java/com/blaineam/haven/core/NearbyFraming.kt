package com.blaineam.haven.core

/**
 * The pure half of the nearby link: who an endpoint says it is, and carrying a frame too big for one
 * Nearby BYTES payload. No Android or Play services imports, so it is tested on the JVM.
 */

/**
 * Which connected endpoint goes by which identity. An endpoint is named "account12:device12" (the
 * first 12 characters of each id). The name is NOT authenticated: it only picks a route. Everything
 * sent to it stays sealed to the account that asked.
 */
class NearbyPeerNames {
    private val names = java.util.concurrent.ConcurrentHashMap<String, String>()

    fun put(endpointId: String, name: String) { names[endpointId] = name }
    fun remove(endpointId: String) { names.remove(endpointId) }
    fun clear() = names.clear()

    /** The endpoints among [connected] that name themselves as one of [accountHex]'s devices. */
    fun endpointsFor(accountHex: String, connected: Collection<String>): List<String> =
        connected.filter { id -> names[id]?.let { matches(it, accountHex) } == true }

    companion object {
        private const val ID_CHARS = 12

        private const val TAG_PREFIX = "t1:"

        /**
         * What a device advertises: a fresh random [nonce] and a tag only someone who already knows the
         * account id can recompute. A bystander sees a name that changes every time the mesh restarts
         * and tells them nothing; a contact who has the account id matches it in [matches].
         */
        fun beaconName(accountHex: String, nonce: ByteArray): String {
            val n = nonce.joinToString("") { "%02x".format(it) }
            return TAG_PREFIX + n + ":" + tag(accountHex, n)
        }

        private fun tag(accountHex: String, nonceHex: String): String {
            val mac = javax.crypto.Mac.getInstance("HmacSHA256")
            mac.init(javax.crypto.spec.SecretKeySpec(accountHex.lowercase().toByteArray(), "HmacSHA256"))
            val out = mac.doFinal(("haven-nearby-v1:$nonceHex").toByteArray())
            return out.take(6).joinToString("") { "%02x".format(it) }
        }

        fun matches(name: String, accountHex: String): Boolean {
            if (accountHex.length < ID_CHARS) return false
            if (name.startsWith(TAG_PREFIX)) {
                val rest = name.substring(TAG_PREFIX.length).split(':')
                if (rest.size != 2 || rest[0].length != 8 || rest[1].length != 12) return false
                val expect = tag(accountHex, rest[0].lowercase())
                // Constant-time compare; the tag is not secret but there is no reason to leak timing.
                return java.security.MessageDigest.isEqual(expect.toByteArray(), rest[1].lowercase().toByteArray())
            }
            val colon = name.indexOf(':')
            return colon == ID_CHARS && name.regionMatches(0, accountHex, 0, ID_CHARS, ignoreCase = true)
        }
    }
}

/**
 * Transport-level fragments: `[F7 'H' 'V' 01][u64 message id][u16 index][u16 count][data]`, big-endian.
 * The first byte is no Haven frame type, so a build without this logs the type and drops the fragment.
 */
object NearbyFragments {
    /** The largest BYTES payload every Play services release has accepted. */
    const val FRAGMENT_BYTES = 32 * 1024
    const val HEADER_BYTES = 16
    const val DATA_BYTES = FRAGMENT_BYTES - HEADER_BYTES
    /** The largest frame that will be rebuilt: room for a big circle's post-quantum key commit. */
    const val MAX_FRAME_BYTES = 4 * 1024 * 1024
    const val MAX_FRAGMENTS = (MAX_FRAME_BYTES + DATA_BYTES - 1) / DATA_BYTES
    private val MAGIC = byteArrayOf(0xF7.toByte(), 'H'.code.toByte(), 'V'.code.toByte(), 1)

    fun isFragment(bytes: ByteArray): Boolean =
        bytes.size >= MAGIC.size && MAGIC.indices.all { bytes[it] == MAGIC[it] }

    /** [frame] as fragments, or null when it is too big for any receiver to rebuild. */
    fun split(frame: ByteArray, messageId: Long): List<ByteArray>? {
        if (frame.size > MAX_FRAME_BYTES || frame.size <= DATA_BYTES) return null
        val count = (frame.size + DATA_BYTES - 1) / DATA_BYTES
        return (0 until count).map { i ->
            val from = i * DATA_BYTES
            val len = minOf(DATA_BYTES, frame.size - from)
            val out = java.nio.ByteBuffer.allocate(HEADER_BYTES + len)
            out.put(MAGIC).putLong(messageId).putShort(i.toShort()).putShort(count.toShort())
            out.put(frame, from, len)
            out.array()
        }
    }
}

/**
 * Rebuilds fragmented frames, per endpoint. Everything here is peer-controlled, so every field is
 * bounded, nothing is allocated from a declared length, and memory is capped per endpoint and overall.
 */
class NearbyReassembler(
    private val maxPartialsPerEndpoint: Int = 8,
    private val maxBytesPerEndpoint: Int = 8 * 1024 * 1024,
    private val maxBytesTotal: Int = 16 * 1024 * 1024,
) {
    private class Partial(val count: Int) {
        val parts = HashMap<Int, ByteArray>()
        var bytes = 0
    }

    /** endpoint → message id → partial, oldest first. */
    private val partials = LinkedHashMap<String, LinkedHashMap<Long, Partial>>()
    private var total = 0

    val bufferedBytes: Int @Synchronized get() = total

    /** A whole frame when [bytes] is one or completes one; null while incomplete or refused. */
    @Synchronized
    fun accept(endpointId: String, bytes: ByteArray): ByteArray? {
        if (!NearbyFragments.isFragment(bytes)) return bytes
        if (bytes.size <= NearbyFragments.HEADER_BYTES || bytes.size > NearbyFragments.FRAGMENT_BYTES) return null
        val head = java.nio.ByteBuffer.wrap(bytes, 4, NearbyFragments.HEADER_BYTES - 4)
        val id = head.long
        val index = head.short.toInt() and 0xFFFF
        val count = head.short.toInt() and 0xFFFF
        if (count < 2 || count > NearbyFragments.MAX_FRAGMENTS || index >= count) return null
        val data = bytes.copyOfRange(NearbyFragments.HEADER_BYTES, bytes.size)

        val mine = partials.getOrPut(endpointId) { LinkedHashMap() }
        var p = mine[id]
        if (p != null && p.count != count) { discard(mine, id); return null }   // two stories under one id
        if (p == null) {
            while (mine.size >= maxPartialsPerEndpoint) discard(mine, mine.keys.first())
            p = Partial(count)
            mine[id] = p
        }
        if (p.parts.containsKey(index)) return null
        if (p.bytes + data.size > NearbyFragments.MAX_FRAME_BYTES) { discard(mine, id); return null }
        p.parts[index] = data
        p.bytes += data.size
        total += data.size
        // Over a cap: this endpoint's older partials go first, then this one.
        while (mine.values.sumOf { it.bytes } > maxBytesPerEndpoint || total > maxBytesTotal) {
            val oldest = mine.keys.firstOrNull { it != id }
            if (oldest == null) { discard(mine, id); return null }
            discard(mine, oldest)
        }
        if (p.parts.size < p.count) return null
        discard(mine, id)
        val out = java.io.ByteArrayOutputStream(p.bytes)
        for (i in 0 until p.count) out.write(p.parts.getValue(i))
        val frame = out.toByteArray()
        return frame.takeUnless { NearbyFragments.isFragment(it) }   // never nested
    }

    private fun discard(mine: LinkedHashMap<Long, Partial>, id: Long) {
        mine.remove(id)?.let { total -= it.bytes }
    }

    /** The endpoint disconnected: what it had half sent is gone. */
    @Synchronized
    fun drop(endpointId: String) {
        partials.remove(endpointId)?.values?.forEach { total -= it.bytes }
    }

    @Synchronized
    fun clear() { partials.clear(); total = 0 }
}

/** A targeted route to one account's nearby devices. [NearbyTransport] is the real one. */
interface NearbyLink {
    fun isConnected(accountHex: String): Boolean
    /** Send to that account's devices alone, returning once the bytes have crossed. False when none
     *  is connected or the transfer failed, so a bulk sender gets backpressure and learns of a miss. */
    suspend fun sendTo(accountHex: String, frame: ByteArray): Boolean
}

/**
 * Giving a friend who is right here a held post: ALL its media first, then the keys that open the
 * post, then the post, so it appears on their phone already playable. Targeted to that friend only.
 */
object HeldNearby {
    /** `eventId|account` for held posts a friend nearby already has, or is being sent. */
    class Ledger {
        private val sent: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
        fun claim(eventId: String, account: String): Boolean = sent.add("$eventId|$account")
        fun release(eventId: String, account: String) { sent.remove("$eventId|$account") }
        fun clear() = sent.clear()
    }

    /**
     * True when the friend has it all. A missing video, a failed transfer, or a post no longer
     * [stillHeld] (taken back, or already announced the usual way) stops before the post is sent.
     * [heads] and [post] are sealed envelopes; [sendEnvelope] must send to this friend alone.
     */
    suspend fun send(
        media: List<String>,
        videos: Collection<String>,
        hasMedia: (String) -> Boolean,
        sendMedia: suspend (String) -> Boolean,
        stillHeld: () -> Boolean,
        heads: () -> List<ByteArray>,
        post: ByteArray,
        sendEnvelope: suspend (ByteArray) -> Boolean,
    ): Boolean {
        if (videos.any { !hasMedia(it) }) return false
        for (ref in media) {
            if (!stillHeld()) return false
            if (!hasMedia(ref)) continue
            if (!sendMedia(ref)) return false
        }
        for (env in heads() + post) {
            if (!stillHeld()) return false
            if (!sendEnvelope(env)) return false
        }
        return true
    }
}

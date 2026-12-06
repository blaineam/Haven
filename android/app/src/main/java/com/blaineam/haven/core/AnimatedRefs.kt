package com.blaineam.haven.core

import java.util.concurrent.ConcurrentHashMap

/**
 * Which media refs are animated images, learned the first time their bytes are in hand (a store, or
 * the decrypt a tile already pays for) — a ref carries no format, and re-decrypting every photo just
 * to sniff it would double the feed's work. In-memory by design: it re-learns on the next decode.
 */
object AnimatedRefs {
    private val known = ConcurrentHashMap<String, Long>()   // ref → loop ms (0 = unknown) ; absent = not known animated
    private val checkedStatic = ConcurrentHashMap.newKeySet<String>()

    /** Header sniff. The shared Rust sniffer is authoritative (every platform agrees on "animated");
     *  the pure-Kotlin one is the fallback when the native library is not loaded. */
    fun detect(bytes: ByteArray): Boolean = runCatching { uniffi.haven_ffi.emojiSniffImage(bytes)?.animated }
        .getOrNull() ?: AnimatedSniff.isAnimated(bytes)

    /** Record what [bytes] is, for [ref]. Returns true when animated. */
    fun note(ref: String, bytes: ByteArray): Boolean {
        if (detect(bytes)) {
            known[ref] = AnimatedSniff.loopMillis(bytes)
            return true
        }
        checkedStatic.add(ref)
        return false
    }

    fun isAnimated(ref: String): Boolean = known.containsKey(ref)
    fun loopMillis(ref: String): Long = known[ref] ?: 0L
    fun knownStatic(ref: String): Boolean = ref in checkedStatic
}

/** Small byte cache for animated images, so a replay does not decrypt a 10 MB GIF again. */
object AnimatedBytes {
    private const val CAP = 24L * 1024 * 1024
    private val lru = object : LinkedHashMap<String, ByteArray>(8, 0.75f, true) {}
    private var total = 0L

    @Synchronized fun get(key: String): ByteArray? = lru[key]

    @Synchronized fun put(key: String, bytes: ByteArray) {
        if (bytes.size > CAP / 2) return          // one giant GIF must not evict everything else
        lru.remove(key)?.let { total -= it.size }
        lru[key] = bytes; total += bytes.size
        val it = lru.entries.iterator()
        while (total > CAP && it.hasNext()) { val e = it.next(); total -= e.value.size; it.remove() }
    }
}

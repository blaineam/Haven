package com.blaineam.haven.core

/**
 * The custom emoji a circle can use: its own sealed set (anyone adds) followed by the read-only packs
 * of every relay the app holds ([RelayEmojiPacks]). Reads the shared core reducer, so every platform
 * derives the same set from the same log; cached per feed version so rendering a long feed does not
 * re-fold the event log for every token.
 */
object CircleEmojiStore {
    private class Cached(val version: Int, val list: List<CircleEmojiEntry>)
    private val cache = java.util.concurrent.ConcurrentHashMap<String, Cached>()
    @Volatile private var epoch = 0

    fun invalidate(circleId: String? = null) {
        if (circleId == null) cache.clear() else cache.remove(circleId)
        epoch++
    }

    /** This circle's own set, sorted by name. */
    fun entries(circleId: String): List<CircleEmojiEntry> {
        val v = HavenNet.feedVersion.value * 31 + epoch
        cache[circleId]?.let { if (it.version == v) return it.list }
        val list = runCatching {
            HavenNet.engine.circleEmoji(circleId).map {
                CircleEmojiEntry(it.name, it.contentRef, it.animated, it.w.toInt(), it.h.toInt(),
                    it.bytes.toLong(), it.author, it.token)
            }
        }.getOrDefault(emptyList())
        cache[circleId] = Cached(v, list)
        return list
    }

    /** Circle set first, then relay packs; a name already taken by the circle hides the relay's. */
    fun all(circleId: String): List<CircleEmojiEntry> {
        val own = entries(circleId)
        val relay = RelayEmojiPacks.entries()
        if (relay.isEmpty()) return own
        val names = own.mapTo(HashSet()) { it.name }
        return own + relay.filter { names.add(it.name) }
    }

    fun resolve(circleId: String, name: String, ref8: String): CircleEmojiEntry? =
        EmojiTokens.resolve(entries(circleId), name, ref8) ?: EmojiTokens.resolve(RelayEmojiPacks.entries(), name, ref8)

    /** What the composer sends: typed `:name:` → wire token for every name this circle can use. */
    fun rewrite(circleId: String, text: String): String =
        if (!text.contains(':')) text else EmojiTokens.rewriteOutgoing(text, all(circleId))
}

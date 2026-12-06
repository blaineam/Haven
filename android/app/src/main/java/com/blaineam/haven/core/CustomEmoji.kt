package com.blaineam.haven.core

/**
 * Custom emoji, GIF reactions and the inline `:name#ref8:` token — the pure, JVM-testable half of
 * docs/GIFS-AND-CUSTOM-EMOJI.md "Client contract". Mirrors `core/haven-p2p/src/emoji.rs` (same
 * grammar, same caps) so every platform agrees on what a reaction / token means.
 */
object EmojiCaps {
    const val MAX_REACTION_LEN = 96
    /** A GIF in a post / comment / reply / message. */
    const val GIF_COMMENT_BYTES = 16L * 1024 * 1024
    /** A GIF reaction and an animated custom emoji. */
    const val GIF_REACTION_BYTES = 2L * 1024 * 1024
    const val EMOJI_ANIMATED_BYTES = GIF_REACTION_BYTES
    const val EMOJI_STATIC_BYTES = 256L * 1024
    const val EMOJI_EDGE_PX = 256
    const val MAX_SET_ENTRIES = 500
}

/** One custom emoji in a circle's shared set (FFI `CircleEmojiFfi`, decoupled for tests). */
data class CircleEmojiEntry(
    val name: String,
    val contentRef: String,
    val animated: Boolean,
    val w: Int,
    val h: Int,
    val bytes: Long,
    val author: String,
    val token: String,
) {
    val ref8: String get() = EmojiTokens.ref8Of(contentRef)
}

object EmojiNames {
    private val VALID = Regex("[a-z0-9_-]{1,32}")

    fun valid(name: String): Boolean = VALID.matches(name)

    /** A usable name from a file name (`Party Parrot.GIF` → `party-parrot`); null if nothing survives. */
    fun suggest(fileName: String): String? {
        val stem = fileName.substringBeforeLast('.', fileName).lowercase()
        val cleaned = stem.map { if (it in 'a'..'z' || it in '0'..'9' || it == '_' || it == '-') it else '-' }
            .joinToString("").replace(Regex("-{2,}"), "-").trim('-', '_').take(32).trim('-', '_')
        return cleaned.takeIf { valid(it) }
    }

    /** Why [name] cannot be added to a set holding [taken], or null when it can. */
    fun problem(name: String, taken: Collection<String>): Problem? = when {
        name.isEmpty() -> Problem.EMPTY
        !valid(name) -> Problem.INVALID
        name in taken -> Problem.TAKEN
        else -> null
    }

    enum class Problem { EMPTY, INVALID, TAKEN }
}

/** How a reaction string reads (parity with Rust `emoji::parse_reaction`). */
sealed class ReactionKind {
    data class Unicode(val text: String) : ReactionKind()
    data class Custom(val name: String, val ref8: String) : ReactionKind()
    data class Gif(val contentRef: String) : ReactionKind()
}

object EmojiTokens {
    /** The wire token for a custom emoji: `:name#ref8:`. */
    private val TOKEN = Regex(":([a-z0-9_-]{1,32})#([0-9a-fA-F]{8}):")
    /** The typed form `:name:` — never preceded by a letter/digit/`#` (so `10:30:45` and the tail of
     *  a wire token are left alone). */
    private val SHORT = Regex("(?<![A-Za-z0-9#:]):([a-z0-9_-]{1,32}):")

    fun ref8Of(contentRef: String): String =
        contentRef.filter { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }.take(8).lowercase()

    fun tokenFor(name: String, contentRef: String): String? {
        val r = ref8Of(contentRef)
        return if (EmojiNames.valid(name) && r.length == 8) ":$name#$r:" else null
    }

    fun parseReaction(s: String): ReactionKind? {
        if (s.isEmpty() || s.length > EmojiCaps.MAX_REACTION_LEN || s.any { it.isISOControl() }) return null
        if (s.startsWith("gif:")) {
            val r = s.removePrefix("gif:")
            return if (r.isNotEmpty() && r.length <= 80 && r.all { it.isLetterOrDigit() && it.code < 128 || it == '_' || it == '-' })
                ReactionKind.Gif(r) else null
        }
        if (s.startsWith(":")) {
            val m = TOKEN.matchEntire(s) ?: return null
            return ReactionKind.Custom(m.groupValues[1], m.groupValues[2].lowercase())
        }
        return ReactionKind.Unicode(s)
    }

    /** A reaction as plain text for places that cannot draw an image (notifications, Wear). */
    fun displayText(reaction: String): String = when (val k = parseReaction(reaction)) {
        is ReactionKind.Custom -> ":${k.name}:"
        is ReactionKind.Gif -> "🖼 GIF"
        else -> reaction
    }

    /** The media ref inside a `gif:<ref>` reaction, or null. */
    fun gifRefOf(reaction: String): String? = (parseReaction(reaction) as? ReactionKind.Gif)?.contentRef

    fun gifReaction(contentRef: String): String? = "gif:$contentRef".takeIf { parseReaction(it) != null }

    /** A run of body text: plain text, or a wire token. */
    sealed class Seg {
        data class Text(val text: String) : Seg()
        data class Emoji(val name: String, val ref8: String, val raw: String) : Seg()
    }

    fun segments(text: String): List<Seg> {
        val out = ArrayList<Seg>()
        var last = 0
        for (m in TOKEN.findAll(text)) {
            if (m.range.first > last) out += Seg.Text(text.substring(last, m.range.first))
            out += Seg.Emoji(m.groupValues[1], m.groupValues[2].lowercase(), m.value)
            last = m.range.last + 1
        }
        if (last < text.length) out += Seg.Text(text.substring(last))
        return out
    }

    fun hasTokens(text: String): Boolean = text.contains('#') && TOKEN.containsMatchIn(text)

    /** True for a body that is only 1–3 tokens (plus whitespace): rendered "jumbo". */
    fun isJumbo(text: String): Boolean {
        val segs = segments(text)
        val emoji = segs.count { it is Seg.Emoji }
        return emoji in 1..3 && segs.all { it is Seg.Emoji || (it as Seg.Text).text.isBlank() }
    }

    /** `:name:` the user typed → `:name#ref8:` for every name in [set]; unknown names stay as typed. */
    fun rewriteOutgoing(text: String, set: Collection<CircleEmojiEntry>): String {
        if (set.isEmpty() || !text.contains(':')) return text
        val byName = HashMap<String, String>(set.size)
        for (e in set) byName[e.name] = e.token
        return SHORT.replace(text) { m -> byName[m.groupValues[1]] ?: m.value }
    }

    /** The shape a token takes where only text fits (notifications, Wear, a missing image). */
    fun plainFallback(text: String): String = TOKEN.replace(text) { ":${it.groupValues[1]}:" }

    /** Resolve a wire token to the circle's entry: the ref8 pins the image; the name is a hint. */
    fun resolve(set: Collection<CircleEmojiEntry>, name: String, ref8: String): CircleEmojiEntry? =
        set.firstOrNull { it.ref8 == ref8 && it.name == name } ?: set.firstOrNull { it.ref8 == ref8 }

    /** While typing: the shortcode prefix after an unfinished `:` ending at [cursor] (`"par"` for
     *  `"hi :par|"`), or null. Needs ≥ 1 character after the colon so a bare `:` or a smiley stays quiet. */
    fun autocompleteQuery(text: String, cursor: Int): String? {
        val end = cursor.coerceIn(0, text.length)
        var i = end
        while (i > 0 && (text[i - 1] in 'a'..'z' || text[i - 1] in '0'..'9' || text[i - 1] == '_' || text[i - 1] == '-')) i--
        if (i == 0 || text[i - 1] != ':' || i == end) return null
        if (i - 1 > 0 && (text[i - 2].isLetterOrDigit() || text[i - 2] == '#' || text[i - 2] == ':')) return null
        return text.substring(i, end)
    }

    /** Insert `:name: ` over the unfinished shortcode; returns the new text and cursor. */
    fun applyCompletion(text: String, cursor: Int, name: String): Pair<String, Int> {
        val q = autocompleteQuery(text, cursor) ?: return text to cursor
        val start = cursor - q.length - 1
        val insert = ":$name: "
        return (text.substring(0, start) + insert + text.substring(cursor)) to (start + insert.length)
    }

    fun suggestions(set: Collection<CircleEmojiEntry>, query: String, limit: Int = 12): List<CircleEmojiEntry> =
        set.filter { it.name.startsWith(query) }.plus(set.filter { !it.name.startsWith(query) && it.name.contains(query) })
            .take(limit)
}

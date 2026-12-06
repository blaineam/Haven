package com.blaineam.haven.core

/** What an image's header says (the shared Rust sniffer's answer, decoupled from the FFI for tests). */
data class ImageInfo(val format: String, val w: Int, val h: Int, val animated: Boolean)

/** Why an image / name was refused. [code] is the stable word the QA dump reports as `error`. */
enum class Reject(val code: String) {
    NOT_IMAGE("not_image"), TOO_BIG("too_big"), TOO_LARGE_DIMENSIONS("too_large_dimensions"),
    NOT_ANIMATED("not_animated"), BAD_NAME("bad_name"), NAME_TAKEN("name_taken"), SET_FULL("set_full"), FAILED("failed")
}

/** The cap rules of docs/GIFS-AND-CUSTOM-EMOJI.md, pure. Every entry point (UI picker, keyboard paste,
 *  QA driver) goes through these — never around them. */
object IngestRules {
    /** A custom emoji image. A static one the caller may have to shrink first ([needsShrink]). */
    fun checkEmoji(info: ImageInfo?, size: Long): Reject? = when {
        info == null -> Reject.NOT_IMAGE
        info.animated && size > EmojiCaps.EMOJI_ANIMATED_BYTES -> Reject.TOO_BIG
        info.animated && maxOf(info.w, info.h) > EmojiCaps.EMOJI_EDGE_PX -> Reject.TOO_LARGE_DIMENSIONS
        !info.animated && (size > EmojiCaps.EMOJI_STATIC_BYTES || maxOf(info.w, info.h) > EmojiCaps.EMOJI_EDGE_PX) -> Reject.TOO_BIG
        else -> null
    }

    /** A still emoji over the caps is shrunk (long edge ≤ 256, ≤ 256 KB); an animated one cannot be. */
    fun needsShrink(info: ImageInfo?, size: Long): Boolean =
        info != null && !info.animated && (size > EmojiCaps.EMOJI_STATIC_BYTES || maxOf(info.w, info.h) > EmojiCaps.EMOJI_EDGE_PX)

    /** A GIF posted in a post / comment / reply / message (16 MB) or used as a reaction (2 MB). */
    fun checkGif(info: ImageInfo?, size: Long, limit: Long): Reject? = when {
        info == null -> Reject.NOT_IMAGE
        !info.animated -> Reject.NOT_ANIMATED
        size > limit -> Reject.TOO_BIG
        else -> null
    }

    fun checkNewName(name: String, taken: Collection<String>, setSize: Int): Reject? = when {
        setSize >= EmojiCaps.MAX_SET_ENTRIES -> Reject.SET_FULL
        else -> when (EmojiNames.problem(name, taken)) {
            EmojiNames.Problem.TAKEN -> Reject.NAME_TAKEN
            EmojiNames.Problem.EMPTY, EmojiNames.Problem.INVALID -> Reject.BAD_NAME
            null -> null
        }
    }
}

/** Result of staging an image through the shared ingest paths. */
sealed class Ingest {
    data class Ok(val ref: String, val animated: Boolean, val bytes: Long) : Ingest()
    data class Refused(val why: Reject) : Ingest()
}

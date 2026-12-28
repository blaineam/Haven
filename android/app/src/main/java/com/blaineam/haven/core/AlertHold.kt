package com.blaineam.haven.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/**
 * An alert follows its content, never the other way round.
 *
 * Sending: the push that makes a friend's phone sound used to leave while the reaction, comment or
 * post itself was still uploading, so opening it showed a post without it. Members are now woken once
 * the event is in the circle's mailbox and, for photos and voice notes, once there is something of each
 * to look at. (A video holds the whole post: [HeldPostPolicy].)
 *
 * Receiving: a banner for something with pictures waits until one look at each is on this phone.
 *
 * Both waits are bounded by [holdMs]: after that the alert goes out anyway, because an alert that came
 * a little early beats one that never comes. Apple `AlertHold.swift` / desktop `alerthold.rs` parity.
 */
internal object AlertHold {
    const val HOLD_MS = 20_000L
    const val LOOK_MS = 250L

    /** Tests shorten the wait. */
    @Volatile var holdMs = HOLD_MS

    /**
     * For each thing an item shows, the refs that would let someone see it: itself or any small
     * companion of it. What carries no bytes (a location) is left out. A video counts only on the
     * receiving side ([videoStills]) and only by its still: the video itself plays on demand.
     */
    fun firstLooks(media: List<String>, videoStills: Boolean = false): List<List<String>> =
        MediaVariants.displayRefs(media).filterNot { LocalMedia.isSynthetic(it) }.mapNotNull { ref ->
            val small = listOfNotNull(
                MediaVariants.previewFor(ref, media), MediaVariants.thumbFor(ref, media), MediaVariants.posterFor(ref, media))
            when {
                !LocalMedia.isVideo(ref) -> listOf(ref) + small
                videoStills && small.isNotEmpty() -> listOf(ref) + small
                else -> null
            }
        }

    /** The image a GIF reaction (`gif:<ref>`) shows. */
    fun reactionMedia(emoji: String): List<String> =
        if (emoji.startsWith("gif:") && emoji.length > 4) listOf(emoji.substring(4)) else emptyList()

    /**
     * The item of a circle to alert about: the newest one from someone else. One that was taken back is never
     * it, and when the newest was announced and then taken back, neither is the older one behind it.
     */
    fun <T> newest(inbound: List<T>, at: (T) -> ULong, takenBack: (T) -> Boolean, announced: (T) -> Boolean): T? {
        val last = inbound.maxByOrNull(at) ?: return null
        return when {
            !takenBack(last) -> last
            announced(last) -> null
            else -> inbound.filterNot(takenBack).maxByOrNull(at)
        }
    }

    fun ready(looks: List<List<String>>, there: (String) -> Boolean): Boolean = looks.all { any -> any.any(there) }

    /** Wait for the upload ([landed]) and then a look at every picture. False when the hold ran out first. */
    suspend fun wait(landed: CompletableDeferred<Unit>?, looks: List<List<String>>, there: (String) -> Boolean): Boolean =
        withTimeoutOrNull(holdMs) {
            landed?.await()
            while (!ready(looks, there)) delay(LOOK_MS)
            true
        } ?: false
}

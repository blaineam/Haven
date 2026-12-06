package com.blaineam.haven.core

/** Settings → Motion → "Play GIFs". Stored per device. */
enum class MotionSetting(val key: String) {
    AUTO("auto"), TAP("tap"), NEVER("never");

    companion object {
        fun fromKey(k: String?): MotionSetting = values().firstOrNull { it.key == k } ?: AUTO
    }
}

/**
 * The calm-animation rules of docs/GIFS-AND-CUSTOM-EMOJI.md §4, as a pure state machine (the clock
 * is passed in, so it is deterministic under test; the Compose side only reports visibility and
 * obeys [playing]).
 *
 *  - Plays when ≥ [VISIBLE] of it is on screen, for [runMillis] (≥ 2 loops, ≥ 3 s, ≤ 6 s), then
 *    rests on its poster. Tap replays.
 *  - At most ONE large image plays at a time (the most visible); emoji-sized ones play together.
 *  - After resting (or leaving mid-play) it plays again on the next entry that follows ≥
 *    [REARM_MS] off screen.
 *  - TAP mode never auto-starts; NEVER mode never plays at all, tap included.
 */
class PlaybackScheduler {
    companion object {
        const val VISIBLE = 0.5f
        const val REARM_MS = 1000L
        const val MIN_RUN_MS = 3000L
        const val MAX_RUN_MS = 6000L

        /** Finite play length for a loop of [loopMs] (unknown loop ⇒ the 3 s floor). */
        fun runMillis(loopMs: Long): Long = minOf(MAX_RUN_MS, maxOf(2 * maxOf(loopMs, 0L), MIN_RUN_MS))

        /** What the user's setting resolves to once the system's own calm-down signals are in. */
        fun effective(setting: MotionSetting, reduceMotion: Boolean, batterySaver: Boolean, dataSaver: Boolean): MotionSetting =
            when {
                setting == MotionSetting.NEVER -> MotionSetting.NEVER
                setting == MotionSetting.TAP -> MotionSetting.TAP
                reduceMotion || batterySaver || dataSaver -> MotionSetting.TAP
                else -> MotionSetting.AUTO
            }
    }

    private class Item(val order: Int) {
        var large = true
        var fraction = 0f
        var loopMs = 0L
        var playing = false
        var playUntil = 0L
        var armed = true
        var hiddenSince: Long? = null
    }

    private val items = LinkedHashMap<String, Item>()
    private var seq = 0
    var mode: MotionSetting = MotionSetting.AUTO

    /** A view reports how visible it is and how big (large = a GIF tile; false = emoji-sized). */
    fun report(id: String, fraction: Float, large: Boolean, loopMs: Long, now: Long) {
        val it = items.getOrPut(id) { Item(seq++) }
        it.large = large
        it.loopMs = loopMs
        val wasVisible = it.fraction >= VISIBLE
        it.fraction = fraction
        val visible = fraction >= VISIBLE
        if (wasVisible && !visible) {
            it.hiddenSince = now
            if (it.playing) it.playing = false    // left mid-play: rest, replay on re-entry
        } else if (!wasVisible && visible) {
            val h = it.hiddenSince
            if (h != null && now - h >= REARM_MS) it.armed = true
            it.hiddenSince = null
        } else if (!visible && it.hiddenSince == null) {
            it.hiddenSince = now
        }
    }

    fun remove(id: String) { items.remove(id) }

    /** Tap = play now (not in NEVER). Replaces any other large image that was playing. */
    fun tap(id: String, now: Long) {
        if (mode == MotionSetting.NEVER) return
        val it = items[id] ?: return
        if (it.large) items.values.forEach { o -> if (o !== it && o.large) o.playing = false }
        start(it, now)
    }

    private fun start(it: Item, now: Long) {
        it.playing = true
        it.armed = false
        it.playUntil = now + runMillis(it.loopMs)
    }

    /** Advance the clock and return the ids that should be animating right now. */
    fun playing(now: Long): Set<String> {
        for (it in items.values) if (it.playing && now >= it.playUntil) it.playing = false
        if (mode == MotionSetting.AUTO) {
            // Emoji-sized: every armed visible one.
            for (it in items.values) if (!it.large && !it.playing && it.armed && it.fraction >= VISIBLE) start(it, now)
            // Large: one at a time, the most visible armed candidate wins.
            if (items.values.none { it.large && it.playing }) {
                items.values.filter { it.large && it.armed && it.fraction >= VISIBLE }
                    .maxWithOrNull(compareBy<Item> { it.fraction }.thenByDescending { it.order })
                    ?.let { start(it, now) }
            }
        }
        return items.filterValues { it.playing }.keys.toSet()
    }

    fun size(): Int = items.size
    fun largeIds(): Set<String> = items.filterValues { it.large }.keys.toSet()

    /** When the soonest running image's run ends — lets the UI sleep instead of polling. */
    fun nextDeadline(): Long? = items.values.filter { it.playing }.minOfOrNull { it.playUntil }
}

/** Window-visibility maths for [AnimationHost] reports, pure. */
object Visibility {
    /** Fraction (0…1) of the rectangle (l,t,r,b) that lies inside a window of [w]×[h] px. */
    fun fraction(l: Float, t: Float, r: Float, b: Float, w: Int, h: Int): Float {
        val area = (r - l) * (b - t)
        if (area <= 0f) return 0f
        val iw = (minOf(r, w.toFloat()) - maxOf(l, 0f)).coerceAtLeast(0f)
        val ih = (minOf(b, h.toFloat()) - maxOf(t, 0f)).coerceAtLeast(0f)
        return iw * ih / area
    }
}

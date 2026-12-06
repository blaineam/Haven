package com.blaineam.haven.core

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.compose.runtime.mutableStateOf
import org.json.JSONObject

/**
 * The ONE shared animation controller (docs/GIFS-AND-CUSTOM-EMOJI.md §4). Every animated image in
 * the app — a GIF tile, an animated custom emoji, a GIF reaction chip — registers here, reports how
 * visible it is, and plays only while [playingIds] contains it. Policy lives in [PlaybackScheduler];
 * this is the clock, the Compose-observable result and the QA counters.
 */
object AnimationHost {
    private val sched = PlaybackScheduler()
    private val handler = Handler(Looper.getMainLooper())
    /** Ids that should be animating right now; Compose reads this. */
    val playingIds = mutableStateOf<Set<String>>(emptySet())
    private var maxLarge = 0
    private var tickPosted = false

    private fun now() = SystemClock.elapsedRealtime()

    @Synchronized fun refreshMode() { sched.mode = MotionPrefs.effective(); tickLocked() }

    @Synchronized fun report(id: String, fraction: Float, large: Boolean, loopMs: Long) {
        if (sched.mode != MotionPrefs.effective()) sched.mode = MotionPrefs.effective()
        sched.report(id, fraction, large, loopMs, now())
        tickLocked()
    }

    @Synchronized fun tap(id: String) { sched.tap(id, now()); tickLocked() }
    @Synchronized fun remove(id: String) { sched.remove(id); tickLocked() }

    private fun tickLocked() {
        val p = sched.playing(now())
        if (p != playingIds.value) playingIds.value = p
        val large = p.count { it in sched.largeIds() }
        if (large > maxLarge) maxLarge = large
        val next = sched.nextDeadline()
        if (next != null && !tickPosted) {
            tickPosted = true
            handler.postDelayed({ synchronized(this) { tickPosted = false; tickLocked() } }, (next - now()).coerceAtLeast(50))
        }
    }

    /** QA dump section `emoji.motion`. */
    @Synchronized fun qaSnapshot(): JSONObject {
        val playing = sched.playing(now()).size
        return JSONObject()
            .put("mode", MotionPrefs.setting.value.key)
            .put("playing", playing)
            .put("resting", (sched.size() - playing).coerceAtLeast(0))
            .put("max_playing_large", maxLarge)
    }
}

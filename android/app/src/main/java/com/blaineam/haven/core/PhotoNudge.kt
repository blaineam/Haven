package com.blaineam.haven.core

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** When "add your photo" was waved away. Mirrors iOS `PhotoNudge.swift`. */
data class PhotoNudgeState(val dismissals: Int = 0, val lastDismissed: Long = 0) {
    /** Only once there is a friend to see it, only while there is no photo, and rarely. */
    fun isDue(hasPhoto: Boolean, friends: Int, now: Long): Boolean =
        !hasPhoto && friends > 0 && dismissals < MAX_DISMISSALS && (dismissals == 0 || now - lastDismissed >= REST_MS)

    /** Hidden for a month, and after the third time for good. */
    fun dismissed(now: Long) = PhotoNudgeState(dismissals + 1, now)

    companion object {
        const val REST_MS = 30L * 24 * 3600 * 1000
        const val MAX_DISMISSALS = 3
    }
}

/** This device's record of the feed's photo suggestion. */
object PhotoNudge {
    private const val COUNT = "dismissals"
    private const val LAST = "lastDismissed"
    private var prefs: android.content.SharedPreferences? = null

    var state by mutableStateOf(PhotoNudgeState())
        private set

    fun init(context: Context) {
        if (prefs != null) return
        val p = context.applicationContext.getSharedPreferences("haven.photoNudge", Context.MODE_PRIVATE)
        prefs = p
        state = PhotoNudgeState(p.getInt(COUNT, 0), p.getLong(LAST, 0))
    }

    fun dismiss() {
        state = state.dismissed(System.currentTimeMillis())
        prefs?.edit()?.putInt(COUNT, state.dismissals)?.putLong(LAST, state.lastDismissed)?.apply()
    }

    /** Factory reset (mirrors [RelayNudge.reset], wired into [startOver]). */
    fun reset() {
        prefs?.edit()?.clear()?.commit()
        state = PhotoNudgeState()
    }
}

package com.blaineam.haven.core

import android.content.Context

/**
 * Google Play distribution: there is NO unlock path in this build. This stub exists only so shared code can
 * call `DirectUnlock.init` and `resumed` unconditionally. The licence verifier, the claim client, the activation UI and
 * their strings and libraries live in `src/direct` and are not compiled into the Play artifact
 * (Scripts/check-play-artifact.mjs checks the built APK/AAB). The Play build keeps the fixed free limits
 * and never mentions a version without them (src/play/.../ui/LimitUi.kt).
 */
object DirectUnlock {
    const val AVAILABLE = false
    fun init(@Suppress("UNUSED_PARAMETER") context: Context) {}
    fun resumed(@Suppress("UNUSED_PARAMETER") context: Context) {}
}

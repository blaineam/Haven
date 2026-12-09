package com.blaineam.haven.core

/**
 * The terms gate's rules, apart from Compose and SharedPreferences so unit tests can pin them.
 * Mirrors Apple `TermsPolicy` (apple/HavenApp/TermsPolicy.swift) and the desktop `Terms` object
 * (desktop/ui/app.js): the same version number everywhere, the same "agreed to this version or a
 * newer one" test, and a gate that cannot be passed any way except agreeing.
 */
object TermsPolicy {
    /** Bump when the terms change materially, so everyone agrees again on next launch. Keep equal to
     *  Apple `TermsPolicy.currentVersion`, desktop `TERMS_VERSION` and the "Version N" on the terms page. */
    const val CURRENT_VERSION = 2

    const val FULL_TERMS_URL = "https://wemiller.com/terms/#haven"
    const val PRIVACY_URL = "https://wemiller.com/privacy/#haven"

    /** True when a stored acceptance covers the current terms. Missing or older versions do not. */
    fun isAccepted(storedVersion: Int, current: Int = CURRENT_VERSION): Boolean = storedVersion >= current
}

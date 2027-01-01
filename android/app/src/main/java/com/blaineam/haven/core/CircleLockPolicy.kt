package com.blaineam.haven.core

/**
 * The rules behind the per-circle lock, free of Android so they can be unit tested. Same rules as the
 * Apple app's `CircleLockPolicy`; [CircleLock] and the circle menu apply them.
 */
internal object CircleLockPolicy {
    /** What it takes to apply a change to a circle's lock setting. */
    enum class Change {
        /** Nothing changes. */
        NONE,

        /** Apply at once: turning the lock on never needs the owner's say-so. */
        APPLY,

        /** Only after the device owner authenticates: turning the lock off. */
        REQUIRES_AUTHENTICATION,

        /** Turning it off can't be allowed now: nothing here can ask the owner. */
        REFUSE,
    }

    /**
     * [deviceHasScreenLock] is false only when the device has no PIN, pattern or password at all. Then no
     * owner check could ever pass, and refusing would trap the person out of their own circle, so the
     * lock comes off. Any other failure to ask is not an answer, and the lock stays.
     */
    fun change(currentlyLocked: Boolean, to: Boolean, deviceHasScreenLock: Boolean, canAsk: Boolean): Change = when {
        currentlyLocked == to -> Change.NONE
        to || !deviceHasScreenLock -> Change.APPLY
        canAsk -> Change.REQUIRES_AUTHENTICATION
        else -> Change.REFUSE
    }

    /**
     * What it takes to rename or leave the circle, or change its relays or members. That a locked circle is
     * open says who opened it, not who is holding the device now, so the owner is asked again. Blocking
     * someone never goes through here: getting away from someone doesn't wait for a prompt.
     */
    fun manage(locked: Boolean, deviceHasScreenLock: Boolean, canAsk: Boolean): Change =
        if (!locked) Change.APPLY else change(currentlyLocked = true, to = false, deviceHasScreenLock, canAsk)

    /** May the circle's management screen (members, rename, relays, leave) show? Not while its lock screen does. */
    fun managementVisible(needsUnlock: Boolean): Boolean = !needsUnlock
}

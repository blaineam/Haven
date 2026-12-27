package com.blaineam.haven.core

/**
 * What this device may say to the account's other devices about circles and contacts it doesn't have
 * (Apple `SelfSyncRemoval` parity).
 *
 * NOT HAVING one is no removal. An engine that starts empty (its state file damaged or moved aside) holds
 * nothing but the default circle every engine is born with, and the old test ("some circle is here, so what
 * else is missing was removed") took that circle as proof: the first pass published every other circle and DM
 * of the account as removed. Deliberate removals have records of their own; only those are believed.
 */
internal object SelfSyncRemoval {
    fun intended(key: String, circleDeleted: (String) -> Boolean, contactRemoved: (String) -> Boolean): Boolean = when {
        key.startsWith("circle:") -> circleDeleted(key.removePrefix("circle:"))
        key.startsWith("contact:") -> contactRemoved(key.removePrefix("contact:"))
        else -> true   // `blocked:` lives in its own store: missing there does mean unblocked
    }

    /** The stamp for a changed local record. A circle nobody else is in, on a device that just started empty, is
     *  the boot's own placeholder: stamped "now" it beat the account's real record of that circle (members and
     *  relays included). 1 seeds an absent record and loses to any real one. */
    fun stamp(key: String, now: ULong, startedEmpty: Boolean, emptyCircleKeys: Set<String>): ULong =
        if (startedEmpty && key in emptyCircleKeys) 1uL else now
}

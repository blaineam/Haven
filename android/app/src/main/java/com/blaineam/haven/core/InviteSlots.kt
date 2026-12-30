package com.blaineam.haven.core

/**
 * The bookkeeping rules of friend requests that wait (docs/OFFLINE-FRIEND-INVITES.md), apart from
 * the network so they can be tested: who has answered which of my links, when a request is sent
 * again, and which blobs are worth downloading. Same numbers as iOS `FriendInviteRules` and the
 * desktop engine.
 */
object InviteSlots {
    private const val DAY = 24L * 3600L
    /** How long a link is shared (the core's default ticket lifetime). */
    const val LINK_SECS = 30 * DAY
    /** How long an ignored request stays quiet. */
    const val IGNORE_SECS = 30 * DAY
    /** A waiting request is sent again after this: a relay keeps one for 30 days at most, and the
     *  person it is for may be away for longer. */
    const val RESEND_SECS = 7 * DAY
    /** How long I keep asking somebody who never answers. */
    const val ASK_SECS = 90 * DAY
    /** Requests one link has open at a time (a relay holds at most 64 blobs for one inviter). */
    const val MAX_GUESTS = 64

    /** One friend's answer to one of my links. [slot] is empty for the key older versions share. */
    data class Guest(val slot: String, val acceptorHex: String, val seenAt: Long, @Volatile var grantedAt: Long) {
        fun toJson(): org.json.JSONObject =
            org.json.JSONObject().put("s", slot).put("a", acceptorHex).put("at", seenAt).put("g", grantedAt)
    }
    fun guestFrom(o: org.json.JSONObject) =
        Guest(o.optString("s", ""), o.getString("a"), o.optLong("at", 0), o.optLong("g", 0))

    /** Answers to a link are read for a month after it stops being shared: a friend may have answered
     *  on its last day, while I was away. (Replacing the link ends it at once.) */
    fun readable(issuedAt: Long, now: Long): Boolean = now - issuedAt <= LINK_SECS + IGNORE_SECS

    /** Approving a request needs its link's secret, so a link outlives its reading time while one waits. */
    fun keepLink(issuedAt: Long, guests: List<Guest>, now: Long): Boolean =
        readable(issuedAt, now) || guests.any { it.grantedAt == 0L && now - it.seenAt < IGNORE_SECS }

    /** [sealed]: what is parked can be opened by the link's owner only (false = an earlier version sent it). */
    fun dueToSend(granted: Boolean, landed: Boolean, landedAt: Long, sealed: Boolean, now: Long): Boolean =
        !granted && (!landed || !sealed || now - landedAt >= RESEND_SECS)

    /** Whose place a new answer may take on a full link; -1 = nobody's, [MAX_GUESTS] are waiting. A link
     *  can live for years: whoever was answered, or left unanswered for a month, makes room. */
    fun roomFrom(guests: List<Guest>, now: Long): Int =
        guests.indexOfFirst { it.grantedAt != 0L || now - it.seenAt >= IGNORE_SECS }

    /**
     * May the blob at a key be downloaded now? -1 = no, its request is on screen; 0 = yes; otherwise
     * at most once every that many seconds. An approved slot: daily (a friend who was away longer than
     * a relay keeps the answer asks again). The shared key, once read: every ten minutes, because the
     * next friend on an older Haven writes over the last one's request there.
     */
    fun recheckAfter(sharedGuests: List<Guest>?, known: Guest?, onScreen: (String) -> Boolean): Long = when {
        sharedGuests != null ->
            if (sharedGuests.any { it.slot.isEmpty() && (it.grantedAt != 0L || onScreen(it.acceptorHex)) }) 600L else 0L
        known == null -> 0L
        known.grantedAt != 0L -> DAY
        onScreen(known.acceptorHex) -> -1L
        else -> 0L
    }
}

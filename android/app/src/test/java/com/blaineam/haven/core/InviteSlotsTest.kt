package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InviteSlotsTest {
    private val day = 24L * 3600L
    private val now = 1_800_000_000L
    private fun guest(slot: String = "ab", hex: String = "a", granted: Long = 0, seen: Long = now) =
        InviteSlots.Guest(slot, hex, seen, granted)

    @Test fun an_answer_from_the_links_last_day_is_still_read_when_i_come_back() {
        assertTrue(InviteSlots.readable(now - 40 * day, now))
        assertFalse(InviteSlots.readable(now - 61 * day, now))
    }

    @Test fun a_link_with_an_unanswered_request_is_kept_until_the_request_is_a_month_old() {
        assertTrue(InviteSlots.keepLink(now - 70 * day, listOf(guest(seen = now - 5 * day)), now))
        assertFalse(InviteSlots.keepLink(now - 70 * day, listOf(guest(seen = now - 31 * day)), now))
        assertFalse(InviteSlots.keepLink(now - 70 * day, listOf(guest(granted = now)), now))
    }

    @Test fun a_request_is_sent_until_it_lands_then_weekly_until_it_is_answered() {
        assertTrue(InviteSlots.dueToSend(granted = false, landed = false, landedAt = 0, sealed = true, now = now))
        assertFalse(InviteSlots.dueToSend(granted = false, landed = true, landedAt = now - 6 * day, sealed = true, now = now))
        assertTrue(InviteSlots.dueToSend(granted = false, landed = true, landedAt = now - 7 * day, sealed = true, now = now))
        // Landed before the time was kept: goes out once more, in a slot of its own.
        assertTrue(InviteSlots.dueToSend(granted = false, landed = true, landedAt = 0, sealed = true, now = now))
        assertFalse(InviteSlots.dueToSend(granted = true, landed = true, landedAt = 0, sealed = true, now = now))
        // Sent by an earlier version: again now, not next week.
        assertTrue(InviteSlots.dueToSend(granted = false, landed = true, landedAt = now, sealed = false, now = now))
        assertFalse(InviteSlots.dueToSend(granted = true, landed = true, landedAt = now, sealed = false, now = now))
    }

    @Test fun a_full_link_makes_room_for_whoever_needs_no_answer_any_more() {
        val waiting = List(InviteSlots.MAX_GUESTS) { guest(slot = "$it") }
        assertEquals(-1, InviteSlots.roomFrom(waiting, now))
        assertEquals(2, InviteSlots.roomFrom(waiting.take(2) + guest(granted = now) + waiting.drop(3), now))
        assertEquals(1, InviteSlots.roomFrom(waiting.take(1) + guest(seen = now - 30 * day) + waiting.drop(2), now))
    }

    @Test fun only_what_can_have_changed_is_downloaded() {
        val none: (String) -> Boolean = { false }
        val onScreen: (String) -> Boolean = { it == "a" }
        assertEquals("a new key", 0L, InviteSlots.recheckAfter(null, null, none))
        assertEquals("waiting on screen", -1L, InviteSlots.recheckAfter(null, guest(), onScreen))
        assertEquals("approval still to be written", 0L, InviteSlots.recheckAfter(null, guest(), none))
        assertEquals("approved", day, InviteSlots.recheckAfter(null, guest(granted = 1), none))
        assertEquals("shared key, nobody yet", 0L, InviteSlots.recheckAfter(emptyList(), null, none))
        assertEquals(600L, InviteSlots.recheckAfter(listOf(guest(slot = "")), null, onScreen))
        assertEquals(600L, InviteSlots.recheckAfter(listOf(guest(slot = "", granted = 1)), null, none))
        assertEquals("a slot's guest says nothing about the shared key", 0L, InviteSlots.recheckAfter(listOf(guest(granted = 1)), null, none))
    }

    @Test fun a_guest_survives_being_saved() {
        val g = guest(slot = "cd".repeat(32), hex = "ef".repeat(32), granted = 7)
        assertEquals(g, InviteSlots.guestFrom(org.json.JSONObject(g.toJson().toString())))
    }
}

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
        assertTrue(InviteSlots.dueToSend(granted = false, landed = false, landedAt = 0, now = now))
        assertFalse(InviteSlots.dueToSend(granted = false, landed = true, landedAt = now - 6 * day, now = now))
        assertTrue(InviteSlots.dueToSend(granted = false, landed = true, landedAt = now - 7 * day, now = now))
        // Landed before the time was kept: goes out once more, in a slot of its own.
        assertTrue(InviteSlots.dueToSend(granted = false, landed = true, landedAt = 0, now = now))
        assertFalse(InviteSlots.dueToSend(granted = true, landed = true, landedAt = 0, now = now))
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

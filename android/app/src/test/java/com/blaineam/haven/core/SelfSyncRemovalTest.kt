package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a device that lost its history may tell the account's other devices. */
class SelfSyncRemovalTest {
    @Test fun not_having_a_circle_or_a_contact_is_no_removal() {
        assertFalse(SelfSyncRemoval.intended("circle:fam", { false }, { false }))
        assertFalse(SelfSyncRemoval.intended("circle:dm:a-b", { false }, { true }))
        assertFalse(SelfSyncRemoval.intended("contact:aa", { true }, { false }))
    }

    @Test fun a_recorded_removal_is_one() {
        assertTrue(SelfSyncRemoval.intended("circle:fam", { it == "fam" }, { false }))
        assertTrue(SelfSyncRemoval.intended("contact:aa", { false }, { it == "aa" }))
        assertTrue(SelfSyncRemoval.intended("blocked:aa", { false }, { false }))
    }

    @Test fun the_placeholder_circle_of_an_empty_start_never_wins() {
        val empty = setOf("circle:default")
        assertEquals(1uL, SelfSyncRemoval.stamp("circle:default", 9uL, true, empty))
        assertEquals("a normal start", 9uL, SelfSyncRemoval.stamp("circle:default", 9uL, false, empty))
        assertEquals("a circle with people in it", 9uL, SelfSyncRemoval.stamp("circle:fam", 9uL, true, empty))
    }
}

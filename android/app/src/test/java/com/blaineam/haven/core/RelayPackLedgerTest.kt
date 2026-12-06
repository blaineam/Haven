package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The relay-pack cache's rules: accept, reject-keeps-last-good, image mismatch, removal. */
class RelayPackLedgerTest {
    private fun e(name: String, ref: String) = CircleEmojiEntry(name, ref, false, 64, 64, 900, "pack1", ":$name#${ref.take(8)}:")
    private val a = e("alpha", "aaaaaaaa11111111")
    private val b = e("beta", "bbbbbbbb22222222")

    @Test fun a_verified_manifest_becomes_the_pack_with_unchecked_images() {
        val l = RelayPackLedger()
        assertTrue(l.manifestVerified("r1", "pack1", "Team", 1, listOf(a, b)))
        val p = l.packs().single()
        assertTrue(p.verified); assertEquals(0, p.rejected); assertEquals(1L, p.rev); assertEquals("Team", p.name)
        assertEquals(2, l.usableEntries().size)                       // unchecked ≠ failed: nothing hides it
        val s = l.snapshot().getJSONObject(0).getJSONArray("entries")
        assertFalse(s.getJSONObject(0).getBoolean("image_ok"))        // true only after the hash matched
    }

    @Test fun a_rejected_manifest_keeps_the_last_good_pack_and_counts() {
        val l = RelayPackLedger()
        l.manifestVerified("r1", "pack1", "Team", 3, listOf(a, b))
        l.manifestRejected("r1", "pack1")
        l.manifestRejected("r1", "pack1")
        val p = l.packs().single()
        assertFalse(p.verified)
        assertEquals(2, p.rejected)
        assertEquals(3L, p.rev)                                       // the LAST GOOD pack, unchanged
        assertEquals(listOf("alpha", "beta"), l.usableEntries().map { it.name })
        // The next good fetch heals it; the counter is "since launch" and never resets.
        assertTrue(l.manifestVerified("r1", "pack1", "Team", 3, listOf(a, b)))
        assertTrue(l.packs().single().verified)
        assertEquals(2, l.packs().single().rejected)
    }

    @Test fun a_first_ever_manifest_that_fails_leaves_an_empty_unverified_pack() {
        val l = RelayPackLedger()
        l.manifestRejected("r1", "pack1")
        val p = l.packs().single()
        assertFalse(p.verified); assertEquals(1, p.rejected)
        assertTrue(l.usableEntries().isEmpty())
    }

    @Test fun a_replayed_older_revision_is_refused() {
        val l = RelayPackLedger()
        l.manifestVerified("r1", "pack1", "Team", 5, listOf(a, b))
        assertFalse(l.manifestVerified("r1", "pack1", "Team", 4, listOf(a)))
        assertEquals(5L, l.packs().single().rev)
        assertEquals(2, l.usableEntries().size)
        assertEquals(1, l.packs().single().rejected)
    }

    @Test fun an_image_that_fails_its_hash_is_never_drawn_and_a_match_marks_it_ok() {
        val l = RelayPackLedger()
        l.manifestVerified("r1", "pack1", "Team", 1, listOf(a, b))
        l.imageChecked("pack1", a.contentRef, ok = true)
        l.imageChecked("pack1", b.contentRef, ok = false)
        assertEquals(listOf("alpha"), l.usableEntries().map { it.name })
        assertTrue(l.imageFailed("pack1", b.contentRef))
        val s = l.snapshot().getJSONObject(0).getJSONArray("entries")
        assertTrue(s.getJSONObject(0).getBoolean("image_ok"))
        assertFalse(s.getJSONObject(1).getBoolean("image_ok"))
    }

    @Test fun a_newer_manifest_removes_dropped_entries_and_their_image_state() {
        val l = RelayPackLedger()
        l.manifestVerified("r1", "pack1", "Team", 1, listOf(a, b))
        l.imageChecked("pack1", b.contentRef, ok = false)
        assertTrue(l.manifestVerified("r1", "pack1", "Team", 2, listOf(a)))
        assertEquals(listOf("alpha"), l.usableEntries().map { it.name })
        // The removed ref later returning starts clean (not still marked failed).
        l.manifestVerified("r1", "pack1", "Team", 3, listOf(a, b))
        assertFalse(l.imageFailed("pack1", b.contentRef))
    }

    @Test fun a_pack_the_relay_no_longer_lists_is_dropped_but_other_relays_are_untouched() {
        val l = RelayPackLedger()
        l.manifestVerified("r1", "pack1", "Team", 1, listOf(a))
        l.manifestVerified("r1", "pack2", "Other", 1, listOf(b))
        l.manifestVerified("r2", "pack3", "Elsewhere", 1, listOf(e("gamma", "cccccccc33333333")))
        l.retainOnly("r1", listOf("pack2"))
        assertEquals(setOf("pack2", "pack3"), l.packs().map { it.id }.toSet())
        assertEquals(setOf("beta", "gamma"), l.usableEntries().map { it.name }.toSet())
        l.retainOnly("r1", emptyList())
        assertEquals(listOf("pack3"), l.packs().map { it.id })
    }
}

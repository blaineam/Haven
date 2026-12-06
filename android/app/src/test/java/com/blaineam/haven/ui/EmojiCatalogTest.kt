package com.blaineam.haven.ui

import com.blaineam.haven.R
import com.blaineam.haven.core.Reject
import com.blaineam.haven.core.Visibility
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The generated emoji data, the draw-filtered catalog built from it, search, and the small UI maths. */
class EmojiCatalogTest {
    private val all = EmojiData.groups.flatMap { it.second }

    @Test fun the_generated_data_is_the_full_unicode_set() {
        assertEquals(9, EmojiData.groups.size)
        assertTrue("only ${all.size} emoji", all.size > 1800)
        assertEquals("no duplicate glyphs", all.size, all.map { it[0] }.toSet().size)
        val thumbs = all.first { it[0] == "👍" }
        assertEquals("thumbs up", thumbs[1])
        assertEquals(3 + 5, thumbs.size)                       // glyph, name, version, five skin tones
        val flags = EmojiData.groups.first { it.first == "Flags" }.second
        assertTrue("flags must not fold into one entry", flags.size > 250)
        assertTrue(all.none { it[1].contains("skin tone") })
    }

    @Test fun build_keeps_everything_when_the_device_can_draw_it_all() {
        val groups = EmojiCatalog.build(EmojiData.groups) { _, _ -> true }
        assertEquals(all.size, groups.sumOf { it.second.size })
        assertEquals(5, groups.flatMap { it.second }.first { it.glyph == "👍" }.variants.size)
    }

    @Test fun build_hides_what_an_older_device_cannot_draw_and_drops_empty_groups() {
        val old = EmojiCatalog.build(EmojiData.groups) { _, v -> v <= EmojiCatalog.ALWAYS_DRAWABLE }
        val oldCount = old.sumOf { it.second.size }
        assertTrue(oldCount in 1 until all.size)
        assertTrue(old.flatMap { it.second }.none { it.glyph == "🫨" })     // shaking face is Emoji 15.0
        assertTrue(EmojiCatalog.build(EmojiData.groups) { _, _ -> false }.isEmpty())
        // A variant the device cannot draw is dropped but its base stays.
        val partial = EmojiCatalog.build(EmojiData.groups) { g, _ -> !g.endsWith("🏿") }
        val thumbs = partial.flatMap { it.second }.first { it.glyph == "👍" }
        assertEquals(4, thumbs.variants.size)
    }

    @Test fun search_matches_names_and_the_glyph_itself() {
        val groups = EmojiCatalog.build(EmojiData.groups) { _, _ -> true }
        assertEquals(listOf("👍"), EmojiCatalog.search("thumbs up", groups).map { it.glyph }.filter { it == "👍" })
        assertEquals("👍", EmojiCatalog.search("👍", groups).single().glyph)
        assertTrue(EmojiCatalog.search("   ", groups).isEmpty())
        assertTrue(EmojiCatalog.search("zzzznotanemoji", groups).isEmpty())
        assertTrue(EmojiCatalog.search("HEART", groups).size > 5)            // case-insensitive
    }

    @Test fun every_refusal_has_its_own_user_message() {
        val res = Reject.values().map { rejectMessage(it) }
        assertTrue(res.all { it != 0 })
        assertEquals(rejectMessage(Reject.TOO_BIG), rejectMessage(Reject.TOO_LARGE_DIMENSIONS))
        assertNotEquals(rejectMessage(Reject.BAD_NAME), rejectMessage(Reject.NAME_TAKEN))
        assertEquals(R.string.gif_err_not_animated, rejectMessage(Reject.NOT_ANIMATED))
    }

    @Test fun visibility_fraction_is_the_share_of_the_view_inside_the_window() {
        assertEquals(1f, Visibility.fraction(10f, 10f, 110f, 110f, 1080, 1920), 0.001f)
        assertEquals(0.5f, Visibility.fraction(0f, 1820f, 100f, 2020f, 1080, 1920), 0.001f)   // half off the bottom
        assertEquals(0.5f, Visibility.fraction(-50f, 0f, 50f, 100f, 1080, 1920), 0.001f)      // half off the left
        assertEquals(0f, Visibility.fraction(0f, 2000f, 100f, 2100f, 1080, 1920), 0.001f)
        assertEquals(0f, Visibility.fraction(5f, 5f, 5f, 50f, 1080, 1920), 0f)                // zero-area
        assertFalse(Visibility.fraction(0f, 0f, 100f, 100f, 50, 50) > 0.26f)
    }
}

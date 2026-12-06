package com.blaineam.haven.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Caps and name rules every add/paste/QA path shares, the dump section, and My GIFs. */
class EmojiIngestTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun img(w: Int, h: Int, animated: Boolean) = ImageInfo(if (animated) "gif" else "png", w, h, animated)
    private val KB = 1024L
    private val MB = 1024L * 1024

    @Test fun static_emoji_over_the_caps_must_shrink_but_animated_must_be_rejected() {
        assertNull(IngestRules.checkEmoji(img(128, 128, false), 100 * KB))
        assertTrue(IngestRules.needsShrink(img(512, 512, false), 100 * KB))
        assertTrue(IngestRules.needsShrink(img(64, 64, false), 300 * KB))
        assertFalse(IngestRules.needsShrink(img(64, 64, true), 5 * MB))          // an animation can't be re-encoded here
        assertEquals(Reject.TOO_BIG, IngestRules.checkEmoji(img(64, 64, true), 2 * MB + 1))
        assertEquals(Reject.TOO_LARGE_DIMENSIONS, IngestRules.checkEmoji(img(512, 64, true), MB))
        assertNull(IngestRules.checkEmoji(img(256, 256, true), 2 * MB))
        assertEquals(Reject.NOT_IMAGE, IngestRules.checkEmoji(null, 10))
    }

    @Test fun gif_caps_are_16mb_for_posts_and_2mb_for_reactions() {
        assertNull(IngestRules.checkGif(img(300, 300, true), 16 * MB, EmojiCaps.GIF_COMMENT_BYTES))
        assertEquals(Reject.TOO_BIG, IngestRules.checkGif(img(300, 300, true), 16 * MB + 1, EmojiCaps.GIF_COMMENT_BYTES))
        assertNull(IngestRules.checkGif(img(300, 300, true), 2 * MB, EmojiCaps.GIF_REACTION_BYTES))
        assertEquals(Reject.TOO_BIG, IngestRules.checkGif(img(300, 300, true), 2 * MB + 1, EmojiCaps.GIF_REACTION_BYTES))
        assertEquals(Reject.NOT_ANIMATED, IngestRules.checkGif(img(300, 300, false), 10, EmojiCaps.GIF_COMMENT_BYTES))
        assertEquals(Reject.NOT_IMAGE, IngestRules.checkGif(null, 10, EmojiCaps.GIF_COMMENT_BYTES))
    }

    @Test fun new_names_are_checked_against_the_set() {
        assertNull(IngestRules.checkNewName("fresh", listOf("party"), 1))
        assertEquals(Reject.NAME_TAKEN, IngestRules.checkNewName("party", listOf("party"), 1))
        assertEquals(Reject.BAD_NAME, IngestRules.checkNewName("Bad Name", emptyList(), 0))
        assertEquals(Reject.BAD_NAME, IngestRules.checkNewName("", emptyList(), 0))
        assertEquals(Reject.SET_FULL, IngestRules.checkNewName("x", emptyList(), EmojiCaps.MAX_SET_ENTRIES))
        assertEquals("bad_name", Reject.BAD_NAME.code)
    }

    @Test fun dump_section_has_the_exact_shape_and_counts() {
        val e = CircleEmojiEntry("party", "img_abcdef0123456789", true, 64, 64, 900, "a1", ":party#abcdef01:")
        val resolves = { _: String, n: String, r: String -> n == "party" && r == "abcdef01" }
        val texts = listOf("c" to "hi :party#abcdef01: :ghost#11111111:", "c" to "no emoji")
        val sec = EmojiDump.section(listOf(e, e), texts,
            listOf("❤️", "👍", ":party#abcdef01:", "gif:img_x"), resolves,
            JSONObject().put("mode", "auto").put("playing", 1).put("resting", 2).put("max_playing_large", 1),
            JSONObject().put("animated", true).put("bytes", 5).put("attached", true), JSONObject())
        val set = sec.getJSONArray("circle_set")
        assertEquals(1, set.length())                                  // de-duplicated across circles
        assertEquals("party", set.getJSONObject(0).getString("name"))
        assertEquals("img_abcdef0123456789", set.getJSONObject(0).getString("ref"))
        assertTrue(set.getJSONObject(0).getBoolean("animated"))
        assertEquals(900L, set.getJSONObject(0).getLong("bytes"))
        assertEquals(1, sec.getJSONObject("inline").getInt("resolved"))
        assertEquals(1, sec.getJSONObject("inline").getInt("unresolved"))
        val chips = sec.getJSONObject("reaction_chips")
        assertEquals(2, chips.getInt("emoji")); assertEquals(1, chips.getInt("custom")); assertEquals(1, chips.getInt("gif"))
        assertEquals("auto", sec.getJSONObject("motion").getString("mode"))
        assertTrue(sec.getJSONObject("last_gif").getBoolean("attached"))
        assertTrue(sec.has("last_op"))
        assertEquals(0, sec.getJSONArray("relay_packs").length())
    }

    @Test fun my_gifs_saves_animated_only_within_the_cap_and_dedupes() {
        val lib = MyGifsLibrary(tmp.newFolder("gifs"))
        assertEquals(Reject.NOT_ANIMATED, lib.save(ByteArray(10), animated = false).second)
        assertEquals(Reject.TOO_BIG, lib.save(ByteArray((EmojiCaps.GIF_COMMENT_BYTES + 1).toInt()), animated = true).second)
        val a = lib.save(byteArrayOf(1, 2, 3), animated = true).first!!
        val again = lib.save(byteArrayOf(1, 2, 3), animated = true).first!!
        assertEquals(a.id, again.id)
        assertEquals(1, lib.list().size)
        assertTrue(a.reactionEligible)
        lib.save(ByteArray((EmojiCaps.GIF_REACTION_BYTES + 5).toInt()), animated = true)
        assertEquals(2, lib.list().size)
        assertEquals(1, lib.list().count { !it.reactionEligible })
        lib.remove(a.id)
        assertEquals(1, lib.list().size)
    }
}

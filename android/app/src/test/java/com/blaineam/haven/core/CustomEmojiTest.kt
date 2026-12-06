package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Token grammar, name rules and the typing helpers — parity with core/haven-p2p/src/emoji.rs. */
class CustomEmojiTest {
    private fun entry(name: String, ref: String) = CircleEmojiEntry(
        name, ref, false, 64, 64, 900, "a1", EmojiTokens.tokenFor(name, ref)!!)

    private val set = listOf(entry("party", "img_abcdef0123456789"), entry("shipit", "img_00ff00ff99"))

    @Test fun names_follow_the_shared_grammar() {
        assertTrue(EmojiNames.valid("party-parrot_2"))
        assertFalse(EmojiNames.valid("Party"))
        assertFalse(EmojiNames.valid(""))
        assertFalse(EmojiNames.valid("a".repeat(33)))
        assertEquals("party-parrot", EmojiNames.suggest("Party Parrot.GIF"))
        assertEquals("a-b", EmojiNames.suggest("a  b.png"))
        assertNull(EmojiNames.suggest("###.png"))
        assertEquals(EmojiNames.Problem.TAKEN, EmojiNames.problem("party", listOf("party")))
        assertEquals(EmojiNames.Problem.INVALID, EmojiNames.problem("No Spaces", emptyList()))
        assertNull(EmojiNames.problem("fresh", listOf("party")))
    }

    @Test fun token_matches_the_rust_builder() {
        // Rust: custom_reaction("ship", "ABCDEF0123") == ":ship#abcdef01:"; non-hex chars of the ref are skipped.
        assertEquals(":ship#abcdef01:", EmojiTokens.tokenFor("ship", "ABCDEF0123"))
        assertEquals(":party#abcdef01:", EmojiTokens.tokenFor("party", "img_abcdef0123456789"))
        assertNull(EmojiTokens.tokenFor("Ship", "ABCDEF0123"))
        assertNull(EmojiTokens.tokenFor("ship", "zz"))
    }

    @Test fun reactions_parse_into_three_kinds() {
        assertEquals(ReactionKind.Unicode("❤️"), EmojiTokens.parseReaction("❤️"))
        assertEquals(ReactionKind.Custom("shipit", "abcdef01"), EmojiTokens.parseReaction(":shipit#abcdef01:"))
        assertEquals(ReactionKind.Gif("img_abc-12"), EmojiTokens.parseReaction("gif:img_abc-12"))
        for (bad in listOf("", ":x:", ":Bad#abcdef01:", ":ok#zzzzzzzz:", ":ok#abcdef0:", "gif:", "gif:a b", "a\nb", "x".repeat(97))) {
            assertNull("$bad should be rejected", EmojiTokens.parseReaction(bad))
        }
        assertEquals("gif:img_abc", EmojiTokens.gifReaction("img_abc"))
    }

    @Test fun typed_shortcodes_become_tokens_only_for_known_names() {
        assertEquals("hi :party#abcdef01: and :nope:", EmojiTokens.rewriteOutgoing("hi :party: and :nope:", set))
        // Already-wire tokens, times and URLs are left alone.
        val wire = "x :party#abcdef01: y"
        assertEquals(wire, EmojiTokens.rewriteOutgoing(wire, set))
        assertEquals("at 10:30:45 ok", EmojiTokens.rewriteOutgoing("at 10:30:45 ok", set))
        assertEquals("a:party:b", EmojiTokens.rewriteOutgoing("a:party:b", set))   // glued to a word: not a shortcode
        assertEquals("", EmojiTokens.rewriteOutgoing("", set))
    }

    @Test fun body_splits_into_text_and_emoji_and_resolves() {
        val segs = EmojiTokens.segments("a :party#abcdef01: b")
        assertEquals(3, segs.size)
        val e = segs[1] as EmojiTokens.Seg.Emoji
        assertEquals("party", e.name)
        assertEquals("party", EmojiTokens.resolve(set, e.name, e.ref8)?.name)
        // Same image under a different name still resolves (ref8 pins the image).
        assertEquals("party", EmojiTokens.resolve(set, "renamed", "abcdef01")?.name)
        assertNull(EmojiTokens.resolve(set, "party", "11111111"))
        assertEquals("a :party: b", EmojiTokens.plainFallback("a :party#abcdef01: b"))
    }

    @Test fun one_to_three_tokens_alone_are_jumbo() {
        assertTrue(EmojiTokens.isJumbo(":party#abcdef01:"))
        assertTrue(EmojiTokens.isJumbo(" :party#abcdef01:  :shipit#00ff00ff: "))
        assertFalse(EmojiTokens.isJumbo(":party#abcdef01: hi"))
        assertFalse(EmojiTokens.isJumbo(":a#abcdef01::a#abcdef01::a#abcdef01::a#abcdef01:"))
        assertFalse(EmojiTokens.isJumbo("plain"))
    }

    @Test fun autocomplete_tracks_the_unfinished_shortcode() {
        assertEquals("par", EmojiTokens.autocompleteQuery("hi :par", 7))
        assertEquals("p", EmojiTokens.autocompleteQuery(":p", 2))
        assertNull(EmojiTokens.autocompleteQuery("hi :", 4))                // bare colon
        assertNull(EmojiTokens.autocompleteQuery("hi :par ", 8))            // space ends it
        assertNull(EmojiTokens.autocompleteQuery("a:par", 5))               // glued to a word
        assertNull(EmojiTokens.autocompleteQuery("10:30", 5))
        val (text, cur) = EmojiTokens.applyCompletion("hi :par rest", 7, "party")
        assertEquals("hi :party:  rest", text)
        assertEquals(11, cur)
        assertEquals(listOf("party"), EmojiTokens.suggestions(set, "par").map { it.name })
        assertEquals(listOf("shipit"), EmojiTokens.suggestions(set, "hip").map { it.name })
    }
}

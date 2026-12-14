package com.blaineam.haven.core

import com.blaineam.haven.ui.EmojiData
import com.blaineam.haven.ui.Palettes
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Haven Plus gate logic, and the spec table pinned to docs/paid-tier.json (same file every client tests). */
class PlusPolicyTest {
    private fun spec(): JSONObject {
        var d = File(System.getProperty("user.dir")!!)
        while (!File(d, "docs/paid-tier.json").isFile) d = d.parentFile ?: error("cannot locate docs/paid-tier.json")
        return JSONObject(File(d, "docs/paid-tier.json").readText())
    }

    private fun strings(a: org.json.JSONArray) = (0 until a.length()).map { a.getString(it) }

    @Test fun specTableMatchesJson() {
        val j = spec()
        val p = j.getJSONObject("products")
        assertFalse("no monthly plan", p.has("monthly"))
        assertEquals("5.99", p.getJSONObject("yearly").getString("usd"))
        assertEquals("14.99", p.getJSONObject("lifetime").getString("usd"))
        assertEquals(PlusPolicy.PRODUCT_YEARLY, p.getJSONObject("yearly").getString("id"))
        assertEquals(PlusPolicy.PRODUCT_LIFETIME, p.getJSONObject("lifetime").getString("id"))
        val l = j.getJSONObject("limits")
        assertEquals(l.getInt("freeVideoSeconds"), PlusPolicy.FREE_VIDEO_SECONDS)
        assertEquals(l.getInt("paidVideoSeconds"), PlusPolicy.PAID_VIDEO_SECONDS)
        assertEquals(l.getInt("freeVoiceSeconds"), PlusPolicy.FREE_VOICE_SECONDS)
        assertEquals(l.getInt("paidVoiceSeconds"), PlusPolicy.PAID_VOICE_SECONDS)
        assertEquals(strings(j.getJSONArray("freeEmojiGroups")).toSet(), PlusPolicy.freeEmojiGroups)
        assertEquals(strings(j.getJSONArray("freePalettes")).toSet(), PlusPolicy.freePalettes)
        assertEquals(strings(j.getJSONArray("paidPalettes")), PlusPolicy.paidPalettes)
    }

    @Test fun paidCapEqualsTodaysReceiveCap() {
        assertEquals(MediaTargets.MAX_VIDEO_SECONDS, PlusPolicy.PAID_VIDEO_SECONDS)
    }

    @Test fun everyPaletteIsFreeOrPaidExactlyOnce() {
        val all = Palettes.all.map { it.id }.toSet()
        assertEquals(all, PlusPolicy.freePalettes + PlusPolicy.paidPalettes)
        assertTrue((PlusPolicy.freePalettes intersect PlusPolicy.paidPalettes.toSet()).isEmpty())
        assertTrue(PlusPolicy.isPaletteFree(Palettes.DEFAULT_ID))
    }

    @Test fun freeEmojiGroupsExistInTheCatalog() {
        val names = EmojiData.groups.map { it.first }.toSet()
        assertTrue(names.containsAll(PlusPolicy.freeEmojiGroups))
    }

    @Test fun emojiGate() {
        assertTrue(PlusPolicy.canUseEmojiGroup("Smileys & Emotion", Tier.FREE))
        assertTrue(PlusPolicy.canUseEmojiGroup("People & Body", Tier.FREE))
        assertFalse(PlusPolicy.canUseEmojiGroup("Animals & Nature", Tier.FREE))
        assertTrue(PlusPolicy.canUseEmojiGroup("Animals & Nature", Tier.PLUS))
    }

    @Test fun paletteGate() {
        assertTrue(PlusPolicy.canUsePalette("sunset", Tier.FREE))
        assertTrue(PlusPolicy.canUsePalette("neutral", Tier.FREE))
        assertFalse(PlusPolicy.canUsePalette("ocean", Tier.FREE))
        assertTrue(PlusPolicy.canUsePalette("ocean", Tier.PLUS))
        // Chooser fallback only; plus keeps a saved paid palette.
        assertEquals("sunset", PlusPolicy.chooserPaletteId("grape", Tier.FREE))
        assertEquals("grape", PlusPolicy.chooserPaletteId("grape", Tier.PLUS))
        assertEquals("neutral", PlusPolicy.chooserPaletteId("neutral", Tier.FREE))
    }

    @Test fun mediaLimits() {
        assertEquals(180, PlusPolicy.videoLimitSeconds(Tier.FREE))
        assertEquals(900, PlusPolicy.videoLimitSeconds(Tier.PLUS))
        assertEquals(180, PlusPolicy.voiceLimitSeconds(Tier.FREE))
        assertEquals(900, PlusPolicy.voiceLimitSeconds(Tier.PLUS))
        assertTrue(PlusPolicy.videoAllowed(180.0, Tier.FREE))
        assertFalse(PlusPolicy.videoAllowed(180.5, Tier.FREE))
        assertTrue(PlusPolicy.videoAllowed(900.0, Tier.PLUS))
        assertTrue(PlusPolicy.voiceAllowed(180, Tier.FREE))
        assertFalse(PlusPolicy.voiceAllowed(181, Tier.FREE))
    }

    @Test fun tierIsPlusOnlyWithALicence() {
        assertEquals(Tier.FREE, PlusPolicy.tier(false))
        assertEquals(Tier.PLUS, PlusPolicy.tier(true))
    }

    @Test fun newLimitsMatchSpec() {
        val l = spec().getJSONObject("limits")
        assertEquals(l.getInt("freeMediaPerPost"), PlusPolicy.FREE_MEDIA_PER_POST)
        assertEquals(l.getInt("paidMediaPerPost"), PlusPolicy.PAID_MEDIA_PER_POST)
        assertEquals(l.getInt("freeCallParticipants"), PlusPolicy.FREE_CALL_PARTICIPANTS)
        assertEquals(l.getInt("highQualityImageMaxDimension"), PlusPolicy.HQ_STILL_LONG_EDGE)
    }

    @Test fun mediaPerPostAddingOnlyAndOverCapDraftStillSends() {
        assertEquals(10, PlusPolicy.mediaPerPostLimit(Tier.FREE, gated = true))
        assertEquals(30, PlusPolicy.mediaPerPostLimit(Tier.PLUS, gated = true))
        assertEquals(4, PlusPolicy.mediaSlotsLeft(4, 2, Tier.FREE, gated = true))
        assertEquals(0, PlusPolicy.mediaSlotsLeft(14, 0, Tier.FREE, gated = true))   // over-cap draft: no more slots, send is never blocked
    }

    @Test fun playBuildIsNeverGatedByTheNewRules() {
        assertEquals(30, PlusPolicy.mediaPerPostLimit(Tier.FREE, gated = false))
        assertTrue(PlusPolicy.customEmojiAllowed(Tier.FREE, usedBefore = false, gated = false))
        assertTrue(PlusPolicy.gifAllowed(Tier.FREE, usedBefore = false, gated = false))
        assertTrue(PlusPolicy.highQualityAllowed(Tier.FREE, gated = false))
        assertTrue(PlusPolicy.sendOriginalAllowed(Tier.FREE, gated = false))
        assertTrue(PlusPolicy.callSizeAllowed(9, Tier.FREE, gated = false))
    }

    @Test fun directBuildGatesAndGrandfathersByLocalUse() {
        assertFalse(PlusPolicy.customEmojiAllowed(Tier.FREE, usedBefore = false, gated = true))
        assertTrue(PlusPolicy.customEmojiAllowed(Tier.FREE, usedBefore = true, gated = true))
        assertTrue(PlusPolicy.customEmojiAllowed(Tier.PLUS, usedBefore = false, gated = true))
        assertFalse(PlusPolicy.gifAllowed(Tier.FREE, usedBefore = false, gated = true))
        assertTrue(PlusPolicy.gifAllowed(Tier.FREE, usedBefore = true, gated = true))
        assertFalse(PlusPolicy.highQualityAllowed(Tier.FREE, gated = true))
        assertFalse(PlusPolicy.sendOriginalAllowed(Tier.FREE, gated = true))
        assertTrue(PlusPolicy.callSizeAllowed(3, Tier.FREE, gated = true))
        assertFalse(PlusPolicy.callSizeAllowed(4, Tier.FREE, gated = true))
        assertTrue(PlusPolicy.callSizeAllowed(12, Tier.PLUS, gated = true))
    }
}

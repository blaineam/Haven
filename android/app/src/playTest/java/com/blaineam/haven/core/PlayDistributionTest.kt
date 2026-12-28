package com.blaineam.haven.core

import com.blaineam.haven.R
import com.blaineam.haven.ui.limitMessage
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

/** Runs in the default (Play) build only: no unlock path, and not one word about a paid version. The artifact scan is Scripts/check-play-artifact.mjs. */
class PlayDistributionTest {
    @Test fun playBuildHasNoUnlockPath() {
        assertFalse(DirectUnlock.AVAILABLE)
        assertFalse("nothing is shown locked", Entitlement.showsLocked)
        // Neither the licence classes nor the paid-features sheet are on the Play classpath at all.
        for (n in listOf("com.blaineam.haven.core.HavenLicence", "com.blaineam.haven.core.LicenceResult",
            "com.blaineam.haven.ui.PlusSheetKt", "com.blaineam.haven.ui.DirectUnlockSectionKt", "org.bouncycastle.crypto.signers.Ed25519Signer")) {
            assertTrue("$n must not be compiled into the Play build", runCatching { Class.forName(n) }.isFailure)
        }
    }

    /** What a person can still run into says so in plain words; a control that could not work is not on the screen, so it needs none. */
    @Test fun everyLimitIsExplainedOrItsControlIsAbsent() {
        val met = setOf(Limit.POST_MEDIA, Limit.VOICE_LENGTH, Limit.CALL_SIZE)
        for (l in Limit.entries) if (l in met) assertNotNull("$l needs a sentence", limitMessage(l)) else assertNull("$l", limitMessage(l))
        assertEquals(R.string.limit_post_full, limitMessage(Limit.POST_MEDIA))
        assertEquals(R.string.limit_call_size, limitMessage(Limit.CALL_SIZE))
        assertEquals(R.string.limit_voice_stopped, limitMessage(Limit.VOICE_LENGTH))
    }

    private fun src(): File {
        var d = File(System.getProperty("user.dir")!!)
        while (!File(d, "android/app/src/main/res").isDirectory) d = d.parentFile ?: error("cannot locate android/app/src")
        return File(d, "android/app/src")
    }

    /** (locale folder, name, text) of every string, plural and array item this build ships. */
    private fun texts(): List<Triple<String, String, String>> = listOf("main", "play").flatMap { set ->
        File(src(), "$set/res").listFiles()!!.filter { it.name.startsWith("values") }.flatMap { dir ->
            dir.listFiles()!!.filter { it.extension == "xml" }.flatMap { f ->
                val all = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(f).getElementsByTagName("*")
                (0 until all.length).map { all.item(it) as Element }.filter { it.tagName in setOf("string", "plurals", "string-array") }
                    .map { Triple(dir.name, it.getAttribute("name"), it.textContent) }
            }
        }
    }

    @Test fun noTextInAnyLanguageMentionsAPaidVersion() {
        val all = texts()
        assertTrue("found only ${all.size} strings", all.size > 5000)
        assertEquals("nine languages", 9, all.filter { it.second == "limit_post_full" }.size)
        val paid = Regex("haven\\s*plus|\\bpremium\\b|in-app purchase|\\bpaywall\\b|\\bpaid (feature|version|tier|plan)|\\bfree (version|tier|plan)\\b|\\bfull version\\b|" +
            "licen[cs]e code|stripe|f-droid|sideload|[$€£¥]\\s?\\d+[.,]\\d\\d", RegexOption.IGNORE_CASE)
        val bad = all.filter { it.second.startsWith("plus_") || paid.containsMatchIn(it.third) }
        assertTrue("paid wording in the Play build: $bad", bad.isEmpty())
    }

    /** The new sentences promise nothing: no number to compare, no word for "more elsewhere". */
    @Test fun limitSentencesCarryNoNumbers() {
        for ((where, name, text) in texts().filter { it.second.startsWith("limit_") }) {
            assertFalse("$where $name states a number: $text", text.any { it.isDigit() })
            assertFalse("$where $name mentions Plus: $text", text.contains("Plus"))
        }
    }

    @Test fun nothingPaidIsGivenAway() {
        assertEquals(Tier.FREE, Entitlement.tier)
        assertFalse(Entitlement.canUseHighQuality())
        assertFalse(Entitlement.canSendOriginal())
        assertEquals(10, Entitlement.mediaSlotsLeft(0, 0))
        assertTrue(Entitlement.callSizeAllowed(3))
        assertFalse(Entitlement.callSizeAllowed(4))
    }
}

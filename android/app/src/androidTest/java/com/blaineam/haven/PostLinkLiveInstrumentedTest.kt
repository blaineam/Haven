package com.blaineam.haven

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.Wire
import com.blaineam.haven.core.nowMs
import com.blaineam.haven.ui.PostLinkScreen
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.haven_ffi.Account
import uniffi.haven_ffi.HavenSocial

/**
 * The post a tapped notification opens takes in what arrives while it is open: a friend's reaction and
 * comment, delivered the way the network delivers them (Apple `PostLinkView.follow` parity).
 */
@RunWith(AndroidJUnit4::class)
class PostLinkLiveInstrumentedTest {
    @get:Rule val rule = createComposeRule()

    private fun history(s: HavenSocial): List<ByteArray> =
        s.syncEnvelopes("default").sortedBy { when (it.first().toInt()) { 4 -> 0; 3 -> 1; else -> 2 } }

    private fun arrives(env: ByteArray) {
        val m = HavenNet::class.java.getDeclaredMethod(
            "handleEvent", ByteArray::class.java, String::class.java, Boolean::class.javaPrimitiveType)
        m.isAccessible = true
        m.invoke(HavenNet, Wire.eventPayload("default", env), null, false)
    }

    private fun shows(text: String) = rule.waitUntil(20_000) {
        rule.onAllNodesWithText(text, substring = true).fetchSemanticsNodes().isNotEmpty()
    }

    @Test fun a_reaction_and_a_comment_that_arrive_later_show_on_the_open_post() {
        HavenNet.init(InstrumentationRegistry.getInstrumentation().targetContext)
        val mine = HavenNet.engine
        val friend = HavenSocial(Account.generate().secretSeed())
        mine.addContactBundle("default", friend.myBundle())
        friend.addContactBundle("default", mine.myBundle())
        val words = "the post they react to ${System.nanoTime()}"
        mine.post("default", words, emptyList(), null, null, false, false, nowMs())
        val id = mine.feed("default", nowMs(), null).first { it.body == words }.id
        history(mine).forEach { runCatching { friend.receive("default", it) } }

        rule.setContent { PostLinkScreen("default", id, onDone = {}) }
        shows(words)
        rule.onNodeWithText("🦜", substring = true).assertDoesNotExist()

        friend.react("default", id, "🦜", nowMs())
        history(friend).forEach(::arrives)
        shows("🦜")
        rule.onNodeWithText(words, substring = true).assertIsDisplayed()

        friend.comment("default", id, "and a comment", emptyList(), nowMs())
        history(friend).forEach(::arrives)
        shows("and a comment")
    }
}

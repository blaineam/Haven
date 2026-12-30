package com.blaineam.haven

import android.app.NotificationManager
import android.content.Context
import android.os.ParcelFileDescriptor
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.blaineam.haven.core.OutgoingPost
import com.blaineam.haven.core.PendingAttachment
import com.blaineam.haven.core.PostOutbox
import com.blaineam.haven.core.PostingService
import com.blaineam.haven.core.Prepared
import kotlinx.coroutines.CompletableDeferred
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/** The service Android sees: started by the tap, there while Haven is off the screen, gone when there is nothing left. */
@RunWith(AndroidJUnit4::class)
class PostingServiceTest {
    private val instr = InstrumentationRegistry.getInstrumentation()
    private val ctx: Context = instr.targetContext
    private fun sh(cmd: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(instr.uiAutomation.executeShellCommand(cmd)).use { it.readBytes().decodeToString() }
    private fun inForeground() = sh("dumpsys activity services ${ctx.packageName}/com.blaineam.haven.core.PostingService").contains("isForeground=true")
    private fun waitFor(what: String, cond: () -> Boolean) {
        val end = System.currentTimeMillis() + 20_000
        while (System.currentTimeMillis() < end) { if (cond()) return; Thread.sleep(200) }
        throw AssertionError("timed out waiting for $what")
    }

    @Before fun setUp() { sh("pm grant ${ctx.packageName} android.permission.POST_NOTIFICATIONS"); PostOutbox.init(ctx); PostOutbox.wipe() }
    @After fun tearDown() { PostOutbox.wipe(); ctx.stopService(android.content.Intent(ctx, PostingService::class.java)) }

    @Test fun it_stays_while_a_post_is_made_ready_off_screen_and_leaves_when_it_is_over() {
        ActivityScenario.launch(MainActivity::class.java).use { screen ->
            val gate = CompletableDeferred<Unit>()
            PostOutbox.prepare = { _, _, _, _, _ -> gate.await(); Prepared.Missing }
            val token = PendingAttachment.token()
            java.io.File(ctx.filesDir, "haven-posting/${token.removePrefix(PendingAttachment.PREFIX)}").mkdirs()
            java.io.File(ctx.filesDir, "haven-posting/${token.removePrefix(PendingAttachment.PREFIX)}/source.video").writeBytes(ByteArray(4))
            var p: OutgoingPost? = null
            screen.onActivity {
                PostingService.start(it)
                p = PostOutbox.send("hi", listOf(token), null, null, false, listOf("default"))
            }
            waitFor("the service") { inForeground() }
            screen.moveToState(androidx.lifecycle.Lifecycle.State.CREATED)   // off the screen
            Thread.sleep(5_000)
            assertTrue("still there", inForeground())
            assertTrue("and it says so", ctx.getSystemService(NotificationManager::class.java).activeNotifications
                .any { it.notification.extras.getString("android.title") == ctx.getString(R.string.posting_title) })
            gate.complete(Unit)
            waitFor("its author is asked") { PostOutbox.posts.value.single().hold == OutgoingPost.Hold.MISSING }
            waitFor("the service to leave") { !inForeground() }
            PostOutbox.discard(p!!.id)
        }
    }
}

package com.blaineam.haven.core

import android.os.ParcelFileDescriptor
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * The core-telecom migration on a real Telecom service: a Haven call placed through [CallManager] appears in
 * `dumpsys telecom` as a self-managed call of this app, and ending it removes it. Needs an onboarded install
 * (skipped otherwise). Dials a nonexistent peer, so nothing reaches a real person.
 */
class TelecomCoreTelecomInstrumentedTest {
    private val instr = InstrumentationRegistry.getInstrumentation()
    private val ctx = instr.targetContext

    private fun telecomCalls(): List<String> {
        val dump = ParcelFileDescriptor.AutoCloseInputStream(instr.uiAutomation.executeShellCommand("dumpsys telecom"))
            .use { it.readBytes().decodeToString() }
        return dump.lineSequence().filter { it.contains("Call id=") && it.contains("tpac=ComponentInfo{${ctx.packageName}/") }.toList()
    }

    private fun waitFor(ms: Long, what: String, cond: () -> Boolean) {
        val end = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < end) { if (cond()) return; Thread.sleep(250) }
        throw AssertionError("timed out waiting for $what; telecom calls = ${telecomCalls()}")
    }

    @Test fun a_placed_call_is_a_self_managed_telecom_call_and_ending_it_removes_it() {
        assumeTrue("needs an onboarded install to boot the call stack", CallRuntime.ensureReadyNow(ctx))
        assertTrue(TelecomCalls.register(ctx))
        CallManager.startCall(listOf("ab".repeat(32)), "Friend")
        waitFor(10_000, "the call to reach Telecom") { telecomCalls().any { it.contains("self_mng") } }
        CallManager.hangup()
        waitFor(10_000, "Telecom to drop the ended call") { telecomCalls().isEmpty() }
    }
}

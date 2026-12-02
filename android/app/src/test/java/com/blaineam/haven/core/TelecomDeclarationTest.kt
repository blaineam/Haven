package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * The Telecom integration is wired in the manifest and nowhere a JVM test would notice: drop the
 * permission or the service's guard and calls silently stop being system calls (or, worse, the service
 * becomes bindable by any app). Parsed from source and cross-checked — like [AndroidAutoDeclarationTest].
 */
class TelecomDeclarationTest {
    private fun repoRoot(): File {
        var d = File(System.getProperty("user.dir")!!)
        while (!File(d, "android/app/src/main").isDirectory) {
            d = d.parentFile ?: error("cannot locate repo root from ${System.getProperty("user.dir")}")
        }
        return d
    }
    private val main get() = File(repoRoot(), "android/app/src/main")
    private val ns = "http://schemas.android.com/apk/res/android"

    private fun manifest(): Element {
        val f = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        return f.newDocumentBuilder().parse(File(main, "AndroidManifest.xml")).documentElement
    }
    private fun all(e: Element, tag: String): List<Element> =
        (0 until e.getElementsByTagName(tag).length).map { e.getElementsByTagName(tag).item(it) as Element }
    private fun attr(e: Element, name: String) = e.getAttributeNS(ns, name)

    private val permissions get() = all(manifest(), "uses-permission").map { attr(it, "name") }


    @Test fun `the manifest asks for the own calls permission`() {
        assertTrue(permissions.contains("android.permission.MANAGE_OWN_CALLS"))
    }

    @Test fun `no phone state permission is requested for a self managed account`() {
        for (p in listOf("android.permission.READ_PHONE_STATE", "android.permission.READ_PHONE_NUMBERS",
            "android.permission.CALL_PHONE", "android.permission.ANSWER_PHONE_CALLS")) {
            assertFalse("$p is not needed for a self-managed Telecom account", permissions.contains(p))
        }
    }

    @Test fun `haven no longer declares its own telecom ConnectionService - core-telecom supplies it`() {
        assertTrue(all(manifest(), "service").none { attr(it, "name") == ".core.HavenTelecomService" })
        assertFalse(File(main, "java/com/blaineam/haven/core/HavenTelecomService.kt").exists())
        val gradle = File(main, "../../build.gradle.kts").readText()
        assertTrue("calls go through Jetpack core-telecom", gradle.contains("androidx.core:core-telecom:"))
    }

    @Test fun `the stay connected service is still its own unexported foreground service`() {
        val fg = all(manifest(), "service").single { attr(it, "name") == ".core.ConnectionService" }
        assertEquals("false", attr(fg, "exported"))
        assertTrue(attr(fg, "foregroundServiceType").contains("microphone"))
    }

    @Test fun `the app registers with Telecom through CallsManager with no hold capability`() {
        val src = File(main, "java/com/blaineam/haven/core/TelecomCalls.kt").readText()
        assertTrue(src.contains("registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE)"))
        assertTrue("no hold: the engine has no hold state", src.contains("callCapabilities = 0"))
        assertTrue("an audio call", src.contains("CALL_TYPE_AUDIO_CALL"))
        assertEquals("haven", TelecomPolicy.SCHEME)
    }

    @Test fun `every call entry point goes through CallManager startCall which tries Telecom first`() {
        val cm = File(main, "java/com/blaineam/haven/core/CallManager.kt").readText()
        assertTrue(cm.contains("fun startCall(others: List<String>, name: String, session: String? = null) = onCall {"))
        assertTrue(cm.contains("if (!TelecomCalls.place(others, name, session)) startCallOnCall(others, name, session)"))
        assertTrue("the direct path is what Telecom and its fallback call back into", cm.contains("fun startCallDirect("))
        // nothing outside CallManager/TelecomCalls may dial the engine directly
        val offenders = File(main, "java").walkTopDown().filter { it.isFile && it.extension == "kt" }
            .filter { it.name != "CallManager.kt" && it.name != "TelecomCalls.kt" }
            .filter { it.readText().contains("startCallDirect(") }.map { it.name }.toList()
        assertTrue("startCallDirect is Telecom-internal, found in $offenders", offenders.isEmpty())
    }

    @Test fun `the engine reports every connect and end to Telecom`() {
        val cm = File(main, "java/com/blaineam/haven/core/CallManager.kt").readText()
        assertTrue("an ended call must always reach Telecom", cm.contains("TelecomCalls.onEngineEnded(end)"))
        assertTrue("an incoming call must always reach Telecom", cm.contains("TelecomCalls.reportIncoming()"))
        assertTrue(Regex("TelecomCalls\\.onEngineActive\\(\\)").findAll(cm).count() >= 4)
        assertTrue(cm.contains("TelecomCalls.mirrorSpeaker("))
    }

    // ---- a refused Telecom connection must never take the ring with it ----
    @Test fun `the engine posts the notification and ring BEFORE it tells Telecom`() {
        val cm = File(main, "java/com/blaineam/haven/core/CallManager.kt").readText()
        val show = cm.indexOf("Notifications.showIncomingCall(appContext, name)")
        val report = cm.indexOf("TelecomCalls.reportIncoming()")
        assertTrue(show > 0 && report > 0)
        assertTrue("the ring comes from the engine path, so a Telecom refusal can never remove it", show < report)
    }

    @Test fun `the engine keeps a volatile live flag for Telecom to read from the main thread`() {
        val cm = File(main, "java/com/blaineam/haven/core/CallManager.kt").readText()
        assertTrue(cm.contains("@Volatile var telecomLive = false; private set"))
        assertEquals("set when a call starts ringing and when one starts dialing", 2,
            Regex("""telecomLive = true""").findAll(cm).count())
        assertEquals("cleared by teardown", 1, Regex("""telecomLive = false\n""").findAll(cm).count())
    }

    @Test fun `an incoming call goes through the tolerant decision and only refuses a duplicate or a finished call`() {
        val t = File(main, "java/com/blaineam/haven/core/TelecomCalls.kt").readText()
        val admit = t.substring(t.indexOf("private fun admitIncoming("), t.indexOf("// ---------------------------------------------------------------- system"))
        assertTrue(admit.contains("TelecomPolicy.decideIncoming("))
        assertTrue("the engine's volatile flag counts as live", admit.contains("CallManager.telecomLive"))
        assertTrue("only the duplicate and the gone verdicts are refused",
            admit.contains("REFUSE_GONE || verdict == TelecomPolicy.IncomingVerdict.REFUSE_DUPLICATE"))
        assertTrue("an unverified call is checked after the grace window", admit.contains("TelecomPolicy.GRACE_MS"))
    }

    @Test fun `a stale Telecom session from an earlier call is ended instead of blocking the next one`() {
        val t = File(main, "java/com/blaineam/haven/core/TelecomCalls.kt").readText()
        assertTrue(t.contains("boundSessionId == CallManager.liveSessionId"))
        assertTrue(t.contains("stale Telecom session"))
        assertTrue(t.contains("lastEndedAt = SystemClock.elapsedRealtime()"))
    }
}

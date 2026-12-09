package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * The set of components another app can start is a security boundary. It is pinned here so a new
 * exported component (or a flipped flag) is a deliberate, reviewed change: the launcher activity and
 * its palette aliases, and the two car services that Android Auto binds (host-validated in code).
 */
class ExportedComponentsTest {
    private fun repoRoot(): File {
        var d = File(System.getProperty("user.dir")!!)
        while (!File(d, "android/app/src/main").isDirectory) {
            d = d.parentFile ?: error("cannot locate repo root")
        }
        return d
    }
    private val ns = "http://schemas.android.com/apk/res/android"
    private val manifest get() = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        .newDocumentBuilder().parse(File(repoRoot(), "android/app/src/main/AndroidManifest.xml")).documentElement

    private fun components(): List<Element> =
        listOf("activity", "activity-alias", "service", "receiver", "provider").flatMap { tag ->
            val n = manifest.getElementsByTagName(tag)
            (0 until n.length).map { n.item(it) as Element }
        }

    @Test fun onlyTheLauncherAndTheCarServicesAreExported() {
        val exported = components().filter { it.getAttributeNS(ns, "exported") == "true" }
            .map { it.getAttributeNS(ns, "name") }.toSet()
        val aliases = setOf("Sunset", "Ocean", "Forest", "Rose", "Ember", "Sky", "Grape", "Neutral").map { ".LauncherAlias$it" }
        val expected = setOf(".MainActivity", ".car.HavenCarAppService", ".car.HavenMessagesCarAppService") + aliases
        assertEquals(expected, exported)
    }

    @Test fun everyComponentStatesItsExportedFlag() {
        for (c in components()) {
            assertTrue("${c.getAttributeNS(ns, "name")} must say exported=true|false",
                c.getAttributeNS(ns, "exported") in setOf("true", "false"))
        }
    }

    @Test fun theFileProviderIsPrivateAndGrantsOnlyPerUri() {
        val p = components().first { it.tagName == "provider" }
        assertEquals("false", p.getAttributeNS(ns, "exported"))
        assertEquals("true", p.getAttributeNS(ns, "grantUriPermissions"))
    }

    @Test fun theFcmServiceAndTheCallReceiversAreNotExported() {
        for (n in listOf(".core.HavenFcmService", ".core.ConnectionService", ".core.CallActionReceiver", ".core.CarActionReceiver")) {
            val c = components().first { it.getAttributeNS(ns, "name") == n }
            assertFalse("$n", c.getAttributeNS(ns, "exported") == "true")
        }
    }
}

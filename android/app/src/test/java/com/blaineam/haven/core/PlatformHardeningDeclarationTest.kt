package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/** Manifest / resource / R8 declarations that keep Haven's data on the device and its logs quiet. */
class PlatformHardeningDeclarationTest {
    private fun repoRoot(): File {
        var d = File(System.getProperty("user.dir")!!)
        while (!File(d, "android/app/src/main").isDirectory) {
            d = d.parentFile ?: error("cannot locate repo root from ${System.getProperty("user.dir")}")
        }
        return d
    }
    private val app get() = File(repoRoot(), "android/app")
    private val main get() = File(app, "src/main")
    private val ns = "http://schemas.android.com/apk/res/android"

    private fun xml(f: File): Element =
        DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }.newDocumentBuilder().parse(f).documentElement

    private fun application(): Element = xml(File(main, "AndroidManifest.xml")).getElementsByTagName("application").item(0) as Element

    private val allDomains = setOf("root", "file", "database", "sharedpref", "external",
        "device_root", "device_file", "device_database", "device_sharedpref")

    private fun excludedDomains(parent: Element): Set<String> {
        val out = HashSet<String>()
        val nodes = parent.getElementsByTagName("exclude")
        for (i in 0 until nodes.length) {
            val e = nodes.item(i) as Element
            if (e.getAttribute("path") == ".") out.add(e.getAttribute("domain"))
        }
        return out
    }

    private fun includes(parent: Element): List<Pair<String, String>> {
        val nodes = parent.getElementsByTagName("include")
        return (0 until nodes.length).map { (nodes.item(it) as Element).let { e -> e.getAttribute("domain") to e.getAttribute("path") } }
    }

    /**
     * Backup matrix (Android): Haven's identity, keys and state are bound to this phone's Keystore, so
     * nothing of them may ride any backup. The rules are an ALLOWLIST (one empty directory), so a new file
     * is never backed up by accident. Cloud backup is also refused unless it is end-to-end encrypted;
     * legacy (Android 11 and older, adb) backups exclude every domain.
     */
    @Test fun onlyAnEmptyAllowlistedDirectoryCanRideAnyBackup() {
        val a = application()
        assertEquals("true", a.getAttributeNS(ns, "allowBackup"))
        assertEquals("@xml/data_extraction_rules", a.getAttributeNS(ns, "dataExtractionRules"))
        assertEquals("@xml/backup_rules", a.getAttributeNS(ns, "fullBackupContent"))
        val rules = xml(File(main, "res/xml/data_extraction_rules.xml"))
        val cloud = rules.getElementsByTagName("cloud-backup").item(0) as Element
        assertEquals("true", cloud.getAttribute("disableIfNoEncryptionCapabilities"))
        for (tag in listOf("cloud-backup", "device-transfer")) {
            val section = rules.getElementsByTagName(tag).item(0) as Element
            assertEquals(tag, listOf("file" to "backup/"), includes(section))
            assertTrue("$tag has no exclude-everything shortcut", excludedDomains(section).isEmpty())
        }
        val legacy = xml(File(main, "res/xml/backup_rules.xml"))
        assertEquals(allDomains, excludedDomains(legacy))
        assertTrue(includes(legacy).isEmpty())
    }

    @Test fun releaseBuildsStripVerboseDebugAndInfoLogging() {
        val rules = File(app, "proguard-rules.pro").readText()
        val block = rules.substringAfter("-assumenosideeffects class android.util.Log {").substringBefore("}")
        for (m in listOf("v(...)", "d(...)", "i(...)")) assertTrue(m, block.contains("public static int $m;"))
    }

    @Test fun cleartextIsDeniedForTheFixedHostsTheAppTalksTo() {
        val cfg = xml(File(main, "res/xml/network_security_config.xml"))
        val dc = cfg.getElementsByTagName("domain-config").item(0) as Element
        assertEquals("false", dc.getAttribute("cleartextTrafficPermitted"))
        val domains = (0 until dc.getElementsByTagName("domain").length)
            .map { dc.getElementsByTagName("domain").item(it).textContent.trim() }.toSet()
        for (d in listOf("wemiller.com", "apple.com", "mzstatic.com", "workers.dev")) assertTrue(d, d in domains)
    }

    @Test fun jitpackServesOnlyTheOneLibraryThatLivesThere() {
        val s = File(repoRoot(), "android/settings.gradle.kts").readText()
        val jp = s.substringAfter("https://jitpack.io").substringBefore("\n        }")
        assertTrue(jp.contains("includeGroup(\"com.github.MasayukiSuda\")"))
        assertFalse("avif-coder comes from Maven Central", jp.contains("awxkee"))
        assertEquals(1, Regex("includeGroup").findAll(jp).count())
        assertFalse("no regex wildcard for jitpack", jp.contains("includeGroupByRegex"))
    }
}

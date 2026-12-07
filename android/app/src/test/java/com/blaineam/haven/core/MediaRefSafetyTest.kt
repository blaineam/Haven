package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class MediaRefSafetyTest {
    private val hash = "ab".repeat(32)

    @Test fun well_formed_refs_are_safe() {
        for (p in listOf("img_", "vid_", "aud_", "file_", "i:", "v:", "a:", "")) assertTrue(p, MediaRefSafety.isSafe(p + hash))
        assertTrue(MediaRefSafety.isSafe("img_6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        assertTrue(MediaRefSafety.isSafe("img_" + "a".repeat(128)))
    }

    @Test fun anything_else_is_not() {
        for (r in listOf(null, "", "img_", "../haven_social_state_x.bin", "../../shared_prefs/x.xml",
                         "/data/data/x", "img_/abs", "a/b", "a\\b", "img_a\u0000b", "img_a.b", "..", ".",
                         "img_" + "a".repeat(129), "a".repeat(129), "geo:1,2,Home", "thumb:img_x:img_y", "img_ab cd",
                         // A kindless ref must be a lowercase sha-256 digest, as in the core's validator.
                         "abc", hash.uppercase(), hash + "0", "haven_social_state_x")) {
            assertFalse(r.toString(), MediaRefSafety.isSafe(r))
        }
    }

    @Test fun child_of_stays_inside_the_directory() {
        val root = Files.createTempDirectory("mrs").toFile()
        try {
            val dir = File(root, "media").apply { mkdirs() }
            assertEquals(File(dir, "img_x"), MediaRefSafety.childOf(dir, "img_x"))
            assertNull(MediaRefSafety.childOf(dir, "../x"))
            assertNull(MediaRefSafety.childOf(dir, "a/b"))
            assertNull(MediaRefSafety.childOf(dir, ".."))
            assertNull(MediaRefSafety.childOf(dir, "a\u0000"))
            // A link planted inside the store that points out of it is refused too.
            val outside = File(root, "secret").apply { writeText("s") }
            runCatching { Files.createSymbolicLink(File(dir, "img_link").toPath(), outside.toPath()) }
                .onSuccess { assertNull(MediaRefSafety.childOf(dir, "img_link")) }
        } finally { root.deleteRecursively() }
    }
}

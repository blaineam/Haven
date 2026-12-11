package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Test

/** A peer-supplied media ref must never name a file outside the media dir. */
class MediaRefPathSafetyTest {
    @Test
    fun hostileRefsCollapseToTheInvalidName() {
        for (bad in listOf("../state.json", "img_../../x", "a/b", "vid_/etc/passwd", "..", "img_..\\x", ".stamp", "", "img_", "x\u0000y", "C:evil")) {
            assertEquals(bad, LocalMedia.INVALID_REF_NAME, LocalMedia.bareId(bad))
        }
    }

    @Test
    fun realRefsKeepTheirHash() {
        assertEquals("deadbeef", LocalMedia.bareId("img_deadbeef"))
        assertEquals("deadbeef", LocalMedia.bareId("v:deadbeef"))
        assertEquals("deadbeef", LocalMedia.bareId("deadbeef"))
    }
}

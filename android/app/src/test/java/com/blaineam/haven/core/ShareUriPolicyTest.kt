package com.blaineam.haven.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ShareUriPolicyTest {
    private val roots = listOf("/data/user/0/com.blaineam.haven", "/data/data/com.blaineam.haven",
                               "/data/user_de/0/com.blaineam.haven")
    private val staging = "/data/user/0/com.blaineam.haven/cache/shared-files"

    private fun may(scheme: String?, authority: String?, own: Boolean = false, path: String? = null) =
        ShareUriPolicy.mayRead(ShareUriPolicy.Facts(scheme, authority, own, path), roots, staging)

    @Test fun anotherAppsContentUriIsRead() {
        assertTrue(may("content", "com.google.android.apps.photos.contentprovider", path = "/storage/emulated/0/DCIM/a.jpg"))
        assertTrue("a pipe or stream with no path", may("content", "com.android.providers.media.documents"))
    }

    @Test fun fileAndOtherSchemesAreNever() {
        assertFalse(may("file", null, path = "/data/user/0/com.blaineam.haven/files/haven_social_state_x.bin"))
        assertFalse(may("file", "", path = "/sdcard/a.jpg"))
        assertFalse(may("android.resource", "com.blaineam.haven"))
        assertFalse(may(null, "x"))
        assertFalse("content with no authority", may("content", null))
    }

    @Test fun ourOwnProvidersAreRejectedExceptTheOutgoingStagingDir() {
        assertFalse(may("content", "com.blaineam.haven.files", own = true, path = "/data/user/0/com.blaineam.haven/files/media/img_x"))
        assertFalse("unknown path from our own provider", may("content", "com.blaineam.haven.files", own = true))
        assertTrue(may("content", "com.blaineam.haven.files", own = true, path = "$staging/ab12/report.pdf"))
        assertFalse("a sibling dir that only shares a prefix", may("content", "com.blaineam.haven.files", own = true,
            path = "/data/user/0/com.blaineam.haven/cache/shared-files-evil/x"))
    }

    @Test fun aForeignProviderThatResolvesIntoOurDataDirIsRejected() {
        for (p in listOf("/data/user/0/com.blaineam.haven/files/haven_social_state_x.bin",
                         "/data/data/com.blaineam.haven/shared_prefs/x.xml",
                         "/data/user_de/0/com.blaineam.haven/files/x",
                         "/data/user/0/com.blaineam.haven")) {
            assertFalse(p, may("content", "com.evil.provider", path = p))
        }
        assertTrue("a different package that shares a prefix", may("content", "com.evil.provider",
            path = "/data/user/0/com.blaineam.haven.evil/files/x"))
    }
}

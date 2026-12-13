package com.blaineam.haven.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Runs in the default (Play) build only: the Play distribution has no unlock path. The artifact scan is Scripts/check-play-artifact.mjs. */
class PlayDistributionTest {
    @Test fun playBuildHasNoUnlockPath() {
        assertFalse(DirectUnlock.AVAILABLE)
        // The licence classes are not on the Play classpath at all.
        for (n in listOf("com.blaineam.haven.core.HavenLicence", "com.blaineam.haven.core.LicenceResult", "org.bouncycastle.crypto.signers.Ed25519Signer")) {
            assertTrue("$n must not be compiled into the Play build", runCatching { Class.forName(n) }.isFailure)
        }
    }
}

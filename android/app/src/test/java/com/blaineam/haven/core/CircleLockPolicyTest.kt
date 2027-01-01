package com.blaineam.haven.core

import com.blaineam.haven.core.CircleLockPolicy.Change
import com.blaineam.haven.core.CircleLockPolicy.change
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CircleLockPolicyTest {
    @Test fun turningTheLockOnAppliesAtOnce() {
        for (screenLock in listOf(true, false)) for (canAsk in listOf(true, false))
            assertEquals(Change.APPLY, change(currentlyLocked = false, to = true, deviceHasScreenLock = screenLock, canAsk = canAsk))
    }

    @Test fun turningTheLockOffAsksTheOwner() {
        assertEquals(Change.REQUIRES_AUTHENTICATION, change(currentlyLocked = true, to = false, deviceHasScreenLock = true, canAsk = true))
        assertEquals("no way to ask is not a yes", Change.REFUSE, change(currentlyLocked = true, to = false, deviceHasScreenLock = true, canAsk = false))
    }

    @Test fun aDeviceWithNoScreenLockIsNotATrap() {
        assertEquals(Change.APPLY, change(currentlyLocked = true, to = false, deviceHasScreenLock = false, canAsk = true))
    }

    @Test fun noChangeDoesNothing() {
        assertEquals(Change.NONE, change(currentlyLocked = true, to = true, deviceHasScreenLock = true, canAsk = true))
        assertEquals(Change.NONE, change(currentlyLocked = false, to = false, deviceHasScreenLock = false, canAsk = false))
    }

    @Test fun aLockedCircleCannotBeManaged() {
        assertFalse(CircleLockPolicy.managementVisible(needsUnlock = true))
        assertTrue(CircleLockPolicy.managementVisible(needsUnlock = false))
    }

    @Test fun managingALockedCircleAsksTheOwnerAgainEvenWhileItIsOpen() {
        assertEquals(Change.REQUIRES_AUTHENTICATION, CircleLockPolicy.manage(locked = true, deviceHasScreenLock = true, canAsk = true))
        assertEquals(Change.REFUSE, CircleLockPolicy.manage(locked = true, deviceHasScreenLock = true, canAsk = false))
        assertEquals("no screen lock at all is not a trap", Change.APPLY, CircleLockPolicy.manage(locked = true, deviceHasScreenLock = false, canAsk = true))
        assertEquals("a circle with no lock asks for nothing", Change.APPLY, CircleLockPolicy.manage(locked = false, deviceHasScreenLock = true, canAsk = false))
    }
}

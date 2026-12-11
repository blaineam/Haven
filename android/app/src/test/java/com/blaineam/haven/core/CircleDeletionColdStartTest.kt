package com.blaineam.haven.core

import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Play crash 86a666fb: the first composition read [CircleDeletion.isDeleted] (via HavenNet.feedCircles)
 * before the background engine boot had run [CircleDeletion.init] → "lateinit property appContext has not
 * been initialized". A read before init must be a safe "not deleted", and must not poison the lazy load.
 */
class CircleDeletionColdStartTest {
    private fun reset() {
        val c = CircleDeletion::class.java
        c.getDeclaredField("appContext").apply { isAccessible = true }.let { f ->
            // lateinit backing field: null == uninitialized
            f.set(CircleDeletion, null)
        }
        c.getDeclaredField("loaded").apply { isAccessible = true }.setBoolean(CircleDeletion, false)
        c.getDeclaredField("deletedAt").apply { isAccessible = true }.let { (it.get(CircleDeletion) as MutableMap<*, *>).clear() }
        c.getDeclaredField("recreatedAt").apply { isAccessible = true }.let { (it.get(CircleDeletion) as MutableMap<*, *>).clear() }
    }
    @Before fun setUp() = reset()
    @After fun tearDown() = reset()

    @Test fun readBeforeInitIsNotDeletedAndDoesNotThrow() {
        assertFalse(CircleDeletion.isDeleted("c1abc"))
        assertTrue(CircleDeletion.deletedAtMap().isEmpty())
    }

    @Test fun earlyReadDoesNotHideTombstonesLoadedAfterInit() {
        val ctx = FakeContext()
        CircleDeletion.init(ctx); CircleDeletion.markDeleted("c1gone")
        reset()
        assertFalse(CircleDeletion.isDeleted("c1gone"))   // cold read before init
        CircleDeletion.init(ctx)                          // engine boot catches up
        assertTrue("tombstone must load from prefs once init runs", CircleDeletion.isDeleted("c1gone"))
        ctx.filesDir.deleteRecursively()
    }
}

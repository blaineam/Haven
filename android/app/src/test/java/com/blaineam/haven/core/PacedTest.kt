package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking

class PacedTest {
    private val ran = CopyOnWriteArrayList<Long>()
    private fun now() = System.nanoTime() / 1_000_000

    @Test fun the_first_ask_is_done_at_once_and_the_last_one_is_not_lost() = runBlocking {
        val p = Paced(this, 300) { ran += now() }
        val start = now()
        p.poke(); delay(50)
        assertEquals(1, ran.size)
        repeat(5) { p.poke(); delay(10) }
        assertEquals("not again so soon", 1, ran.size)
        delay(600)
        assertEquals("once for all of those", 2, ran.size)
        assertTrue(ran[1] - start >= 300)
    }

    @Test fun nothing_runs_once_it_is_stopped() = runBlocking {
        val p = Paced(this, 200) { ran += now() }
        p.poke(); delay(50); p.poke(); p.stop(); p.poke()
        delay(400)
        assertEquals(1, ran.size)
    }

    @Test fun slow_work_is_asked_for_less_often() = runBlocking {
        val p = Paced(this, 10) { ran += now(); delay(100) }
        val start = now()
        while (now() - start < 900) { p.poke(); delay(10) }
        p.stop()
        assertTrue("${ran.size} times", ran.size in 1..3)
    }
}

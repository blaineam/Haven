package com.blaineam.haven.core

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Something small, at once (Jan 1, 2027: a small post waited two minutes for a relay). On a virtual clock. */
@OptIn(ExperimentalCoroutinesApi::class)
class QuickSendTest {
    private fun way(word: String, afterMs: Long): suspend () -> String = { delay(afterMs); word }
    private suspend fun TestScope.timed(tries: List<suspend () -> String>, gap: Long, cap: Long, grace: Long = 0): Pair<Map<Int, String>, Long> {
        val t0 = currentTime
        val got = QuickSend.race(backgroundScope, tries, gap, cap, grace) { "ok" in it.values }
        return got to currentTime - t0
    }

    @Test fun a_way_that_hangs_is_not_waited_out() = runTest {
        val (got, ms) = timed(listOf(way("late", 120_000), way("ok", 300)), 2_500, 12_000)
        assertEquals(mapOf(1 to "ok"), got); assertEquals(2_800, ms)
    }

    @Test fun a_way_that_fails_makes_room_at_once_and_a_good_one_is_the_only_one() = runTest {
        val (got, ms) = timed(listOf(way("no", 10), way("no", 10), way("ok", 10)), 2_500, 12_000)
        assertEquals(mapOf(0 to "no", 1 to "no", 2 to "ok"), got); assertEquals(30, ms)
        assertEquals("nothing goes twice while the first way works", mapOf(0 to "ok"), timed(listOf(way("ok", 400), way("ok", 0)), 2_500, 12_000).first)
    }

    @Test fun nobody_there_is_known_in_time() = runTest {
        val (got, ms) = timed(listOf(way("late", 120_000), way("late", 120_000)), 2_500, 12_000)
        assertTrue(got.isEmpty()); assertEquals(12_000, ms)
        assertEquals(0, timed(emptyList(), 2_500, 12_000).second)
    }

    @Test fun the_other_relays_get_a_moment_and_no_more() = runTest {
        assertEquals(mapOf(0 to "ok", 1 to "ok") to 300L, timed(listOf(way("ok", 100), way("ok", 300)), 0, 60_000, 1_000))
        assertEquals(mapOf(0 to "ok") to 1_100L, timed(listOf(way("ok", 100), way("ok", 30_000)), 0, 60_000, 1_000))
    }

    @Test fun an_address_that_failed_a_moment_ago_is_asked_last_but_is_asked() {
        fun a(s: String): QuickSend.Way = QuickSend.Way.Address(s)
        fun again(s: String): QuickSend.Way = QuickSend.Way.Again(s)
        val direct: QuickSend.Way = QuickSend.Way.Direct
        assertEquals(listOf(a("a"), again("a"), a("b"), direct), QuickSend.ways(listOf("a", "b"), emptySet()))
        assertEquals(listOf(a("b"), again("b"), direct, a("a")), QuickSend.ways(listOf("a", "b"), setOf("a")))
        assertEquals(listOf(direct, a("a")), QuickSend.ways(listOf("a"), setOf("a")))
    }

    @Test fun a_poor_connection_is_not_made_to_carry_it_twice_and_no_try_is_far_off() {
        assertEquals(2_500, QuickSend.nextWayMs(1)); assertEquals(12_000, QuickSend.giveUpMs(1))
        assertTrue("30 KB over two bars are there before a second copy goes", QuickSend.nextWayMs(30_000) > 30_000 / 8.192)
        assertTrue(QuickSend.answerMs(1) <= 10_000); assertTrue(QuickSend.answerMs(300_000) in 45_000..60_000); assertEquals(120_000, QuickSend.answerMs(8 shl 20))
        assertEquals(listOf(3_000L, 5_000L, 10_000L, 20_000L, 30_000L, 30_000L), (0..5).map(QuickSend::retryMs))
    }
}

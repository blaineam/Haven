package com.blaineam.haven.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Getting something small out at once (Apple `QuickSend`, desktop `quicksend.rs`).
 *
 * Field report (Jan 1, 2027): a small post waited about two minutes for a relay. Every way to a relay was tried only
 * after the one before it had run out of time (two minutes for an address here), every relay after the one before it,
 * and the next try came after 5, 15, 45 and 135 seconds. Now the next way starts beside the first after a moment.
 */
internal object QuickSend {
    /** Another relay beside the one that says nothing. */
    const val NEXT_RELAY_MS = 2_000L
    /** Once one relay has it, the others get this long before the post counts as sent. They go on all the same. */
    const val OTHERS_MS = 1_000L
    /** Nothing answers at all: wait a little and begin anew, rather than sit out every time limit there is. */
    const val GIVE_UP_MS = 12_000L

    private fun onTwoBarsMs(bytes: Int): Long = bytes.coerceAtLeast(0) * 1_000L / 8_192
    /** When the next way to one relay is tried beside the first. What is not that small gets longer, or a poor
     *  connection would carry it two and three times and never get one through. */
    fun nextWayMs(bytes: Int): Long = 2_500L + onTwoBarsMs(bytes)
    fun giveUpMs(bytes: Int): Long = GIVE_UP_MS + 4 * onTwoBarsMs(bytes)

    /** How long an upload of [bytes] may go without an answer. Two minutes for a marker of one byte held up everything. */
    fun answerMs(bytes: Int): Int =
        if (bytes < 65_536) 10_000 + onTwoBarsMs(bytes).toInt() else if (bytes <= 1_048_576) 45_000 + bytes / 65 else 120_000

    /** Before the next try of something just posted, by how many have failed. */
    fun retryMs(failed: Int): Long = RETRY_S[failed.coerceIn(0, RETRY_S.size - 1)] * 1_000L
    private val RETRY_S = longArrayOf(3, 5, 10, 20, 30)
    /** After that long it is no longer something someone waits for. */
    const val TRY_FOR_MS = 600_000L

    /** Ways to one relay, in the order they are tried. */
    sealed interface Way {
        data class Address(val base: String) : Way
        /** The same address over a new connection: one that died unnoticed takes what it is given and never answers. */
        data class Again(val base: String) : Way
        data object Direct : Way
    }
    /** [resting]: addresses that failed a moment ago. They come last, but they do come. */
    fun ways(addresses: List<String>, resting: Set<String>): List<Way> {
        val out = ArrayList<Way>()
        addresses.filterNot { it in resting }.forEachIndexed { i, a ->
            out.add(Way.Address(a))
            if (i == 0) out.add(Way.Again(a))
        }
        out.add(Way.Direct)
        addresses.filter { it in resting }.mapTo(out) { Way.Address(it) }
        return out
    }

    private sealed interface Event<out T> {
        class Ended<T>(val i: Int, val value: T) : Event<T>
        class Next(val i: Int) : Event<Nothing>
        data object Over : Event<Nothing>
    }

    /**
     * Run [tries] side by side in [scope], each begun [gapMs] after the one before it, or at once when none is running
     * any more. Returns what there is as soon as it is [enough], all have ended or [capMs] is over. Once it is enough,
     * the others get [graceMs]. Those still running then are cancelled, or left to finish by themselves ([letFinish]).
     */
    suspend fun <T> race(scope: CoroutineScope, tries: List<suspend () -> T>, gapMs: Long, capMs: Long,
                         graceMs: Long = 0, letFinish: Boolean = false, enough: (Map<Int, T>) -> Boolean): Map<Int, T> {
        if (tries.isEmpty()) return emptyMap()
        val events = Channel<Event<T>>(Channel.UNLIMITED)
        val running = HashMap<Int, Job>()
        val clocks = ArrayList<Job>()
        val got = LinkedHashMap<Int, T>()
        var begun = 0
        fun tellIn(ms: Long, e: Event<T>) { clocks.add(scope.launch { delay(ms); events.trySend(e) }) }
        fun begin() {
            val i = begun++
            running[i] = scope.launch { events.trySend(Event.Ended(i, tries[i]())) }
            if (gapMs > 0 && begun < tries.size) tellIn(gapMs, Event.Next(begun))
        }
        var done = false
        try {
            tellIn(capMs, Event.Over)
            do begin() while (gapMs == 0L && begun < tries.size)
            var settled = false
            for (e in events) {
                when (e) {
                    is Event.Ended -> {
                        running.remove(e.i)
                        got[e.i] = e.value
                        if (!settled && enough(got)) {
                            settled = true
                            if (graceMs > 0) tellIn(graceMs, Event.Over)
                        }
                        if (settled && (graceMs == 0L || running.isEmpty())) break
                        if (running.isEmpty()) { if (begun < tries.size) begin() else break }
                    }
                    is Event.Next -> if (!settled && e.i == begun) begin()
                    Event.Over -> break
                }
            }
            done = true
        } finally {
            clocks.forEach { it.cancel() }
            if (!letFinish || !done) running.values.forEach { it.cancel() }
        }
        return got
    }
}

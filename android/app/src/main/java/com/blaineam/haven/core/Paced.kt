package com.blaineam.haven.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Work that is asked for often and done now and then, without losing the LAST ask. [poke] runs it at once, then at
 * most every [everyMs] (longer when it is slow, so it never takes more than a quarter of the time), and an ask that
 * comes too soon is done when its turn comes.
 *
 * Only looking at the clock on each ask lost that last one: the posts that arrived just after the media had been
 * asked for were not looked at again until every relay had been read, and one that says nothing takes half a minute.
 */
internal class Paced(private val scope: CoroutineScope, private val everyMs: Long, private val run: suspend () -> Unit) {
    private var asked = false
    private var working = false
    private var stopped = false
    private var tookMs = 0L
    private var endedAt = Long.MIN_VALUE / 2

    fun poke() {
        synchronized(this) {
            if (stopped) return
            asked = true
            if (working) return
            working = true
        }
        scope.launch {
            while (true) {
                val wait = synchronized(this@Paced) { endedAt + maxOf(everyMs, 3 * tookMs) - nowMs() }
                if (wait > 0) delay(wait)
                synchronized(this@Paced) { if (stopped) { working = false; return@launch }; asked = false }
                val start = nowMs()
                runCatching { run() }
                synchronized(this@Paced) {
                    endedAt = nowMs(); tookMs = endedAt - start
                    if (!asked || stopped) { working = false; return@launch }
                }
            }
        }
    }

    /** What still waits its turn is not done any more. */
    fun stop() { synchronized(this) { stopped = true } }

    private fun nowMs() = System.nanoTime() / 1_000_000
}

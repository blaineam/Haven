package com.blaineam.haven.core

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first

/**
 * The waiting line for media transfers, with what is being looked at first. A `Channel` could not do
 * this job: it cannot be reordered, so a photo that came on screen while it already waited somewhere
 * behind a long backlog stayed there, and its new request was dropped as a duplicate.
 *
 *  - [Lane.VIEW]: on screen now. The one asked for LAST goes first: that is where the reader is.
 *  - [Lane.PRIORITY]: just arrived, and the newest posts' small stills. First come, first served.
 *  - [Lane.BACKLOG]: everything else.
 *
 * Each key waits or runs once. Asking again moves it up, never down.
 */
internal class MediaLanes<T>(private val cap: Int = 20_000) {
    enum class Lane { VIEW, PRIORITY, BACKLOG }
    class Taken<T>(val key: String, val job: T, val lane: Lane)

    private val lock = Any()
    private val waiting = Lane.entries.associateWith { LinkedHashMap<String, T>() }
    private val running = HashMap<String, Lane>()
    private val changes = MutableStateFlow(0L)

    /** Put [job] in line, or move it up if it already waits. False when that changed nothing: it is
     *  being worked on, or already waits at least this far forward. */
    fun offer(key: String, lane: Lane, job: T): Boolean {
        synchronized(lock) {
            running[key]?.let { was ->
                if (lane < was) running[key] = lane   // looked at now: it stops giving way to others
                return false
            }
            val held = Lane.entries.firstOrNull { waiting.getValue(it).containsKey(key) }
            if (held != null) {
                if (held < lane || (held == lane && lane != Lane.VIEW)) return false
                waiting.getValue(held).remove(key)
            }
            waiting.getValue(lane)[key] = job
            val back = waiting.getValue(Lane.BACKLOG)
            while (back.size > cap) back.remove(back.keys.first())
        }
        bump()
        return true
    }

    /** The next job no further back than [lowest]; waits until there is one. Call [done] after it. */
    suspend fun take(lowest: Lane): Taken<T> {
        while (true) {
            val seen = changes.value
            poll(lowest)?.let { return it }
            changes.first { it != seen }
        }
    }

    fun poll(lowest: Lane): Taken<T>? = synchronized(lock) {
        for (lane in Lane.entries) {
            if (lane > lowest) return null
            val line = waiting.getValue(lane)
            if (line.isEmpty()) continue
            val key = if (lane == Lane.VIEW) line.keys.last() else line.keys.first()
            @Suppress("UNCHECKED_CAST") val job = line.remove(key) as T
            running[key] = lane
            return Taken(key, job, lane)
        }
        null
    }

    fun done(key: String) { synchronized(lock) { running.remove(key) }; bump() }

    /** Does anything wait or run ahead of the backlog? A backlog download lets it have the link. */
    fun somethingAheadOf(key: String): Boolean = synchronized(lock) {
        running[key] == Lane.BACKLOG &&
            (waiting.getValue(Lane.VIEW).isNotEmpty() || waiting.getValue(Lane.PRIORITY).isNotEmpty() ||
                running.any { it.key != key && it.value != Lane.BACKLOG })
    }

    fun clear() { synchronized(lock) { waiting.values.forEach { it.clear() }; running.clear() }; bump() }

    private fun bump() { synchronized(changes) { changes.value++ } }
}

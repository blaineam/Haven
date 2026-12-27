package com.blaineam.haven.core

import java.io.File
import java.util.UUID

/**
 * The 7-day copy. When a save is about to make the history suddenly much smaller, the file it replaces is kept
 * for a week. Every loss so far had a cause of its own, and each looked like this on the way out. The copy is not
 * merged by itself: a person who left a large circle would get it back. Settings offers it, and a start that finds
 * the history missing takes it.
 *
 * The numbers and rules are the same on every platform: `week_copy` in the core's `store.rs`, `HistoryCopy` in
 * Apple's `StateAtRest.swift`. [base] is one identity's state file name without its extension.
 */
internal class HistoryCopies(private val dir: File, base: String) {
    private val prefix = "$base.week-"

    /** [keptAt]: when the history got smaller (unix seconds). */
    class Copy(val file: File, val keptAt: Long, val bytes: Long)

    /** The largest first. */
    fun list(): List<Copy> = (dir.listFiles() ?: emptyArray()).mapNotNull { f ->
        if (!f.name.startsWith(prefix)) return@mapNotNull null
        f.name.removePrefix(prefix).substringBefore('-').toLongOrNull()?.let { Copy(f, it, f.length()) }
    }.sortedWith(compareByDescending<Copy> { it.bytes }.thenByDescending { it.keptAt })

    /** Erase what has had its week. */
    fun expire(now: Long = System.currentTimeMillis() / 1000) {
        val copies = list()
        toDrop(copies.map { it.keptAt to it.bytes }, now).forEach { copies[it].file.delete() }
    }

    fun erase() = list().forEach { it.file.delete() }

    /** Called right before [live] is replaced by [newBytes] bytes: the copy it made, if it made one. [seal] turns
     *  a plaintext file into a sealed one, so no readable copy stays behind (null = this device can't seal). Best
     *  effort: a full disk must not stop the save. */
    fun keepBefore(live: File, newBytes: Long, seal: ((ByteArray) -> ByteArray)?, now: Long = System.currentTimeMillis() / 1000): File? {
        expire(now)
        if (!live.exists() || !isSuddenShrink(live.length(), newBytes)) return null
        val copy = File(dir, "$prefix$now-${UUID.randomUUID().toString().take(8)}")
        return runCatching {
            val raw = live.readBytes()
            StateFiles.writeCopy(copy, if (seal != null && !SealedState.isSealed(raw)) seal(raw) else raw)
            expire(now)
            copy
        }.onFailure { copy.delete() }.getOrNull()
    }

    companion object {
        const val KEEP_SECS = 7L * 24 * 3600
        /** More than one, so that a second shrink doesn't cost what the first one saved. */
        const val MAX_COPIES = 3

        /** Over a quarter gone at once, and more than a few posts' worth. */
        fun isSuddenShrink(old: Long, new: Long): Boolean = old - new >= 4096 && new * 4 < old * 3

        /** Which of [copies] (kept at, bytes) have had their week, or are the smallest beyond [MAX_COPIES]. */
        fun toDrop(copies: List<Pair<Long, Long>>, now: Long): List<Int> {
            val over = copies.indices.filter { now - copies[it].first >= KEEP_SECS }
            val left = (copies.indices - over.toSet()).sortedBy { copies[it].second }
            return over + left.take(maxOf(0, left.size - MAX_COPIES))
        }
    }
}

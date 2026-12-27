package com.blaineam.haven.core

import java.io.File

/**
 * What this phone authored and no mailbox has taken yet, one small file per sealed event, so that it survives the app being closed. The live retries give up after a few minutes, and the next
 * full catch-up can be a day away: until then the post was on this phone only. Written before the first attempt,
 * removed when a mailbox has it. Never bounded by count: dropping one is losing a post.
 */
internal class EventOutbox(private val dir: File) {
    class Entry(val key: String, val circleId: String, val env: ByteArray)

    fun put(key: String, circleId: String, env: ByteArray) {
        dir.mkdirs()
        val circle = circleId.toByteArray()
        StateFiles.writeAtomic(file(key),
            java.nio.ByteBuffer.allocate(8 + key.length + circle.size + env.size)
                .putInt(key.length).put(key.toByteArray()).putInt(circle.size).put(circle).put(env).array())
    }

    fun remove(key: String) { file(key).delete() }

    /** Hashed: a group conversation's id alone can be longer than a file name may be. */
    private fun file(key: String) = File(dir, HavenKeys.sha256Hex(key.toByteArray()))

    /** Oldest first. A file that can't be read is left out. One older than [KEEP_MS] goes: the daily catch-up has
     *  sent it many times over by then, or there is nowhere left to send it. */
    fun list(now: Long = System.currentTimeMillis()): List<Entry> =
        (dir.listFiles() ?: emptyArray()).filter { !it.name.endsWith(".tmp-write") }.sortedBy { it.lastModified() }.mapNotNull { f ->
            if (now - f.lastModified() > KEEP_MS) { f.delete(); return@mapNotNull null }
            runCatching {
                val b = java.nio.ByteBuffer.wrap(f.readBytes())
                fun part() = ByteArray(b.int).also { b.get(it) }
                Entry(String(part()), String(part()), ByteArray(b.remaining()).also { b.get(it) })
            }.getOrNull()
        }

    fun clear() { dir.deleteRecursively() }

    companion object { const val KEEP_MS = 14L * 24 * 3600 * 1000 }
}

package com.blaineam.haven.core

import android.util.Log
import com.blaineam.haven.core.HistoryHandoffWire as HW
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Per-item media keys, sending side (docs/DECISIONS.md D27; core `mediakeys.rs` and Apple
 * `MediaKeys.swift` are the same job).
 *
 * A linked browser never holds the account key, and the circle keys that open older media are
 * deleted everywhere after a few rotations. This device holds the account key, so it can unwrap one
 * blob's own content key from the blob's last few kilobytes. It does that once for every blob the
 * account's posts name, newest first, and sends the keys signed by the account and sealed to that
 * browser alone. Nothing is uploaded again; the browser then loads from the relay.
 *
 * [HistoryHandoff] drives it, one pass at a time.
 */
class MediaKeysSender(
    private val host: HandoffHost,
    private val file: File,
    private val now: () -> Long = System::currentTimeMillis,
    private val onProgress: () -> Unit = {},
) {
    /** A blob set aside because something that may hold it did not answer, and since when. */
    private data class Held(val circle: String, val ref: String, val since: Long)

    /** One blob of a batch; [since] is set once it has been set aside. */
    private data class Item(val circle: String, val ref: String, val since: Long?)

    private class Job(
        val device: String,
        val requestAt: Long,
        val run: String,
        /** `(circle, ref)` not looked up yet, newest first. */
        var left: List<Pair<String, String>>,
        val total: Int,
    ) {
        var missing = 0
        var batches = 0
        var complete = false
        /** Set aside, longest-waiting retry first. */
        var later: List<Held> = emptyList()
        /** The last pass that saw this job's request still open. */
        var touched = 0L

        /** Blobs not settled yet. */
        val waiting: Int get() = left.size + later.size

        fun toJson(): JSONObject = JSONObject().put("device", device).put("requestAt", requestAt).put("run", run)
            .put("left", JSONArray(left.map { JSONArray().put(it.first).put(it.second) }))
            .put("later", JSONArray(later.map { JSONArray().put(it.circle).put(it.ref).put(it.since) }))
            .put("total", total).put("missing", missing).put("batches", batches).put("complete", complete)
            .put("touched", touched)

        companion object {
            fun from(o: JSONObject): Job {
                val a = o.getJSONArray("left")
                val left = (0 until a.length()).map { a.getJSONArray(it).let { p -> p.getString(0) to p.getString(1) } }
                return Job(o.getString("device"), o.getLong("requestAt"), o.getString("run"), left, o.getInt("total"))
                    .also {
                        it.missing = o.optInt("missing")
                        it.batches = o.optInt("batches")
                        it.complete = o.optBoolean("complete")
                        it.touched = o.optLong("touched")
                        o.optJSONArray("later")?.let { h ->
                            it.later = (0 until h.length()).map { i ->
                                h.getJSONArray(i).let { e -> Held(e.getString(0), e.getString(1), e.getLong(2)) }
                            }
                        }
                    }
            }
        }
    }

    private val lock = Any()
    private val jobs = HashMap<String, Job>()
    /** Requests the person stopped here ("device|at"): never served again. */
    private val declined = LinkedHashSet<String>()
    private var account = ""

    init {
        runCatching {
            val o = JSONObject(file.readText())
            account = o.optString("account")
            o.optJSONArray("declined")?.let { declined.addAll(it.strings()) }
            o.optJSONArray("jobs")?.let { a ->
                for (i in 0 until a.length()) Job.from(a.getJSONObject(i)).let { jobs[it.device] = it }
            }
        }
    }

    /** A file, not preferences: a large library's list of refs is hundreds of kilobytes. */
    private fun save() = synchronized(lock) {
        val o = JSONObject().put("account", account).put("declined", JSONArray(declined.toList()))
            .put("jobs", JSONArray(jobs.values.map { it.toJson() }))
        file.parentFile?.mkdirs()
        MediaFiles.writeAtomic(file, o.toString().toByteArray(Charsets.UTF_8))
        Unit
    }

    /** Any job still being worked through. */
    fun hasJobs(): Boolean = synchronized(lock) { jobs.values.any { !it.complete } }

    /** `(done, total)` of the unfinished job, for the transfer banner. */
    fun progress(): Pair<Int, Int>? = synchronized(lock) {
        jobs.values.firstOrNull { !it.complete }?.let { (it.total - it.waiting) to it.total }
    }

    /** "Cancel transfer": stop, and don't take these requests up again. */
    fun cancel() = synchronized(lock) {
        for (j in jobs.values) if (!j.complete) declined.add("${j.device}|${j.requestAt}")
        jobs.clear()
        save()
    }

    /** Identity switch / factory reset: a job belongs to one account. */
    fun reset() = synchronized(lock) {
        jobs.clear()
        declined.clear()
        account = ""
        file.delete()
        Unit
    }

    /** Answer open requests from my other devices until [deadline]. True if anything was sent. */
    suspend fun serve(deadline: Long): Boolean {
        // Only a device holding the account key can: it opens a recipient entry and signs a batch.
        if (!host.ready() || !host.holdsAccountSeed() || host.suspendHeavyIO()) return false
        val acct = host.accountHex().lowercase()
        if (acct.isEmpty() || host.circleIds().isEmpty()) return false
        val me = host.deviceHex().lowercase()
        synchronized(lock) {
            if (account != acct) {
                if (account.isNotEmpty()) { jobs.clear(); declined.clear() }
                account = acct
                save()
            }
        }
        var did = false
        val open = ArrayList<Pair<String, Long>>()
        for (key in host.laneList(HW.keysRequestPrefix(acct))) {
            if (now() >= deadline) break
            val device = key.substringAfterLast('/').lowercase()
            if (device.length != 64 || device == me) continue
            val req = host.laneGet(key)?.let { HW.KeysRequest.decode(it) } ?: continue
            if (req.done == true) {
                synchronized(lock) { if (jobs.remove(device) != null) save() }
                continue
            }
            if (synchronized(lock) { "$device|${req.at}" in declined }) continue
            // Only a device the account's own signed roster lists (the core refuses to seal to any
            // other as well).
            if (host.accountDevices().none { it.equals(device, ignoreCase = true) }) continue
            var job = synchronized(lock) { jobs[device] }?.takeIf { it.requestAt == req.at }
            if (job == null) {
                if (anotherSourceSends(acct, device, req.at, me)) continue
                val items = ArrayList(host.historyMediaRefs())
                // Kept stories outlive their 24-hour post, so no post names their media any more.
                val named = items.mapTo(HashSet()) { it.second }
                items.addAll(HW.blobRefs(host.keptStoryMedia()).filterNot { it in named }.map { "default" to it })
                job = Job(device, req.at, now().toString(), items, items.size)
                synchronized(lock) { jobs[device] = job; save() }
                Log.i(TAG, "media keys: ${device.take(8)} asked — ${items.size} blobs")
            }
            // Kept stories' keys next: few, and a profile is full of them. Every pass, so a job
            // already under way takes them too. (The next batch is taken from the front.)
            val kept = HW.blobRefs(host.keptStoryMedia()).toSet()
            synchronized(lock) {
                job.left = job.left.sortedByDescending { it.second in kept }
                job.touched = now()
                save()
            }
            if (!job.complete) open.add(device to job.requestAt)
        }
        val stalled = HashSet<String>()
        for (device in HW.keyTurns(open, BATCHES_PER_PASS)) {
            if (now() >= deadline) break
            if (device in stalled) continue
            val job = synchronized(lock) { jobs[device] }?.takeIf { !it.complete } ?: continue
            if (runBatch(job, acct, me)) did = true else stalled.add(device)
        }
        dropAbandoned()
        return did
    }

    /** Jobs whose request no pass has seen for days: the asking device is gone. A job still being
     *  asked for is kept however old it is, so it is never worked through a second time. */
    private fun dropAbandoned() = synchronized(lock) {
        val cutoff = now() - HW.ABANDONED_MS
        if (jobs.values.removeAll { maxOf(it.touched, it.run.toLongOrNull() ?: 0L) < cutoff }) save()
    }

    private suspend fun anotherSourceSends(acct: String, target: String, request: Long, me: String): Boolean {
        for (key in host.laneList(HW.keysManifestPrefix(acct, target))) {
            val m = host.laneGet(key)?.let { HW.KeysManifest.decode(it) } ?: continue
            if (m.source.lowercase() != me && m.forRequest >= request && m.isLive(now())) return true
        }
        return false
    }

    /** Still this job: not cancelled or reset while a lookup was waiting on the network. */
    private fun isCurrent(job: Job) = synchronized(lock) { jobs[job.device] === job }

    /** One batch of one job. True if it moved. */
    private suspend fun runBatch(job: Job, acct: String, me: String): Boolean {
        var did = false
        if (job.waiting > 0) {
            // New blobs first; the ones set aside once every other has had its turn.
            val retrying = job.left.isEmpty()
            val batch = if (retrying) {
                job.later.take(HW.KEY_BATCH).map { Item(it.circle, it.ref, it.since) }
            } else {
                job.left.take(HW.KEY_BATCH).map { Item(it.first, it.second, null) }
            }
            val entries = ArrayList<ByteArray>()
            val setAside = ArrayList<Held>()
            var missing = 0
            var looked = 0
            val started = now()
            for (group in batch.chunked(PARALLEL)) {
                if (looked > 0 && now() - started >= BATCH_BUDGET_MS) break
                if (host.suspendHeavyIO()) return did
                val found = coroutineScope {
                    group.map { async { host.findItemKey(it.circle, it.ref) } }.awaitAll()
                }
                for ((item, f) in group.zip(found)) when (f) {
                    is ItemKeyResult.Found -> entries.add(f.entry)
                    ItemKeyResult.Missing -> missing++
                    ItemKeyResult.Unreachable -> {
                        val since = item.since ?: now()
                        if (now() - since >= GIVE_UP_AFTER_MS) missing++
                        else setAside.add(Held(item.circle, item.ref, since))
                    }
                }
                looked += group.size
                if (!isCurrent(job)) return did
            }
            if (entries.isNotEmpty()) {
                val grant = host.sealItemKeys(job.device, entries)
                if (grant == null) {
                    Log.w(TAG, "media keys: could not seal a batch to ${job.device.take(8)}")
                    return did
                }
                if (!host.lanePut(HW.keysBatchKey(acct, job.device, me, job.run, job.batches), grant)) return did
            }
            synchronized(lock) {
                if (!isCurrent(job)) return did
                if (entries.isNotEmpty()) job.batches++
                if (retrying) job.later = job.later.drop(looked) else job.left = job.left.drop(looked)
                job.later = job.later + setAside
                job.missing += missing
                save()
            }
            putManifest(job, acct, me)
            // Only a blob settled for good is progress. Asking again about the ones set aside is
            // not: counted as such, it would hold the screen for as long as a relay stayed away.
            if (setAside.size < looked) {
                did = true
                onProgress()
            }
        }
        if (job.waiting == 0 && !job.complete && isCurrent(job)) {
            synchronized(lock) { job.complete = true; save() }
            putManifest(job, acct, me)
            onProgress()
            Log.i(TAG, "media keys: sent to ${job.device.take(8)} — ${job.total} blobs, ${job.missing} without a key")
            did = true
        }
        return did
    }

    private suspend fun putManifest(job: Job, acct: String, me: String) {
        val m = HW.KeysManifest(job.run, me, job.requestAt, job.batches, job.complete, now(),
            job.total, job.total - job.waiting, job.missing)
        host.lanePut(HW.keysManifestKey(acct, job.device, me), m.encode())
    }

    companion object {
        /** A blob nobody could be asked about for this long is counted as having no key. */
        const val GIVE_UP_AFTER_MS = 3 * 24 * 3_600_000L
        /** A batch still looking after this long sends what it has: the rest stay for the next one. */
        private const val BATCH_BUDGET_MS = 45_000L
        private const val TAG = "MediaKeys"
        /** Batches worked through per pass, and blobs looked up at once within one. */
        private const val BATCHES_PER_PASS = 5
        private const val PARALLEL = 4
    }
}

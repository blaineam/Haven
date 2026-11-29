package com.blaineam.haven.core

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import org.json.JSONArray
import org.json.JSONObject

/**
 * A post of mine with a video that friends have not been sent yet, because they could not play it:
 * the video is still on its way to a relay they can read. My own devices have it already. Sending at
 * once notified friends of a video that could take any length of time to arrive. Apple
 * `HeldPosts.swift` parity.
 */
data class HeldPost(
    val eventId: String,
    val circleId: String,
    /** The sealed event, exactly as authored. */
    val env: ByteArray,
    val members: List<String>,
    val body: String,
    val media: List<String>,
    val story: Boolean,
) {
    override fun equals(other: Any?): Boolean = other is HeldPost && eventId == other.eventId &&
        circleId == other.circleId && env.contentEquals(other.env) && members == other.members &&
        body == other.body && media == other.media && story == other.story

    override fun hashCode(): Int = eventId.hashCode()
}

/**
 * The held posts, persisted so a process death keeps them. The engine is told the same list
 * (`setHeldEvents`) by HavenNet, so no sync or backfill hands one to a friend.
 */
object HeldPostStore {
    private const val PREFS = "haven.heldposts"
    private var prefs: SharedPreferences? = null
    private val held = mutableStateOf<List<HeldPost>>(emptyList())

    /** Observable: composables reading it recompose when a post is held or released. */
    val items: List<HeldPost> get() = held.value

    /** Bumped when upload progress moves. */
    val progressVersion = mutableIntStateOf(0)

    /** ref → relay → fraction of the upload's windows written there. In memory only. */
    private val windows = HashMap<String, HashMap<String, Double>>()

    @Synchronized
    fun init(context: Context) {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs = p
        windows.clear()
        held.value = decode(p.getString("items", null))
    }

    fun ids(): List<String> = items.map { it.eventId }
    fun isHeld(eventId: String): Boolean = items.any { it.eventId == eventId }

    /** Is [ref] (a video, or one of its companions) part of a post still being held? */
    fun holdsRef(ref: String): Boolean = items.any { p ->
        p.media.any { it == ref || MediaVariants.parsePoster(it)?.second == ref || MediaVariants.parseOriginal(it)?.second == ref } ||
            ref in MediaVariants.allThumbs(p.media) || ref in MediaVariants.allPreviews(p.media)
    }

    @Synchronized
    fun add(post: HeldPost) {
        held.value = held.value.filterNot { it.eventId == post.eventId } + post
        save()
    }

    /** Take it out of the wait: returns it once, so it is announced once. */
    @Synchronized
    fun take(eventId: String): HeldPost? {
        val post = held.value.firstOrNull { it.eventId == eventId } ?: return null
        held.value = held.value.filterNot { it.eventId == eventId }
        for (ref in post.media) windows.remove(ref)
        save()
        return post
    }

    @Synchronized
    fun wipe() {
        held.value = emptyList()
        windows.clear()
        // commit, not apply: "start over" ends the process without flushing queued writes.
        prefs?.edit()?.clear()?.commit()
    }

    /** One more window of [ref] is written on [relay]. Ignored unless a held post is waiting on it. */
    fun noteWindows(relay: String, ref: String, done: Int, total: Int) {
        if (total <= 0 || !holdsRef(ref)) return
        val f = (done.toDouble() / total).coerceIn(0.0, 1.0)
        synchronized(this) {
            if (windows.getOrPut(ref) { HashMap() }.put(relay, f) == f) return
        }
        progressVersion.intValue++
    }

    /** The furthest any relay has got with [ref], or null when nothing was measured. */
    @Synchronized
    fun measured(ref: String): Double? = windows[ref]?.values?.maxOrNull()

    // commit: the hold must be on disk before the engine state that contains the post is, or a kill
    // between the two relaunches with the post in the engine and nothing holding it back.
    private fun save() {
        prefs?.edit()?.putString("items", encode(held.value))?.commit()
    }

    private fun encode(list: List<HeldPost>): String {
        val arr = JSONArray()
        for (p in list) {
            arr.put(JSONObject()
                .put("id", p.eventId).put("circle", p.circleId)
                .put("env", java.util.Base64.getEncoder().encodeToString(p.env))
                .put("members", JSONArray(p.members)).put("body", p.body)
                .put("media", JSONArray(p.media)).put("story", p.story))
        }
        return arr.toString()
    }

    private fun decode(raw: String?): List<HeldPost> {
        if (raw == null) return emptyList()
        val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return emptyList()
        fun strings(a: JSONArray) = (0 until a.length()).map { a.getString(it) }
        return (0 until arr.length()).mapNotNull { i ->
            runCatching {
                val o = arr.getJSONObject(i)
                HeldPost(o.getString("id"), o.getString("circle"),
                    java.util.Base64.getDecoder().decode(o.getString("env")),
                    strings(o.getJSONArray("members")), o.getString("body"),
                    strings(o.getJSONArray("media")), o.getBoolean("story"))
            }.getOrNull()
        }
    }
}

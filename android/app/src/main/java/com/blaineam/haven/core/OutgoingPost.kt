package com.blaineam.haven.core

import org.json.JSONArray
import org.json.JSONObject
import uniffi.haven_ffi.TrackRefFfi

/** A picked photo or video that is not ready yet holds its place in a draft or post with a token. */
object PendingAttachment {
    const val PREFIX = "pending:"
    fun token(): String = PREFIX + java.util.UUID.randomUUID()
    fun isPending(ref: String): Boolean = ref.startsWith(PREFIX)

    /** The item behind [token] is ready ([refs]; none: it could not be read). */
    fun settle(media: List<String>, token: String, refs: List<String>): List<String> =
        media.flatMap { if (it == token) refs else listOf(it) }
}

/**
 * A post someone has sent whose photos or videos are still being made ready. Its files are named after their final
 * bytes, so the post itself can only be sealed once the last one is done; until then this stands in its place.
 * Apple `PostingPlan.swift` parity. Pure, so it is tested on the JVM.
 */
data class OutgoingPost(
    val id: String,
    val body: String,
    /** What goes out, in the order picked, with a [PendingAttachment] token for each item not ready yet. */
    val media: List<String>,
    val targets: List<Target>,
    val music: TrackRefFfi? = null,
    val retentionSecs: Long? = null,
    val highQuality: Boolean = false,
    /** Its author chose to send a video that could not be made smaller as it is. */
    val fullSize: Boolean = false,
    val hold: Hold? = null,
) {
    /**
     * [createdAt] is fixed when Post is tapped. A post's id is made from its author and this time, so however often
     * sending it is taken up again, it is the same post.
     */
    data class Target(val circleId: String, val createdAt: Long, val done: Boolean = false, val eventId: String? = null)

    /** It needs its author before it can go on. */
    enum class Hold {
        /** Something picked could not be read or was refused. */
        MISSING,
        /** A video could not be made smaller. Never sent at full size without a word. */
        FULL_SIZE,
    }

    val tokens: List<String> get() = media.filter(PendingAttachment::isPending)
    val ready: Boolean get() = tokens.isEmpty() && hold == null
    val isEmpty: Boolean get() = media.isEmpty() && music == null && body.isBlank()

    fun landed(token: String, refs: List<String>): OutgoingPost =
        if (token !in media) this
        else copy(media = PendingAttachment.settle(media, token, refs), hold = if (refs.isEmpty()) Hold.MISSING else hold)

    fun done(circleId: String, eventId: String?): OutgoingPost =
        copy(targets = targets.map { if (it.circleId == circleId) it.copy(done = true, eventId = eventId) else it })

    fun toJson(): JSONObject = JSONObject()
        .put("id", id).put("body", body).put("media", JSONArray(media))
        .put("targets", JSONArray().also { a -> targets.forEach {
            a.put(JSONObject().put("c", it.circleId).put("at", it.createdAt).put("done", it.done).put("e", it.eventId ?: ""))
        } })
        .put("music", music?.let { JSONObject().put("id", it.catalogId).put("title", it.title).put("artist", it.artist)
            .put("art", it.artworkUrl).put("ms", it.durationMs.toLong()) } ?: JSONObject.NULL)
        .put("secs", retentionSecs ?: -1L).put("hq", highQuality).put("full", fullSize).put("hold", hold?.name ?: "")

    companion object {
        fun fromJson(o: JSONObject): OutgoingPost? = runCatching {
            val t = o.getJSONArray("targets")
            OutgoingPost(
                id = o.getString("id"), body = o.getString("body"),
                media = o.getJSONArray("media").let { a -> (0 until a.length()).map(a::getString) },
                targets = (0 until t.length()).map { t.getJSONObject(it) }.map {
                    Target(it.getString("c"), it.getLong("at"), it.optBoolean("done"), it.optString("e").ifEmpty { null })
                },
                music = o.optJSONObject("music")?.let {
                    TrackRefFfi(it.getString("id"), it.getString("title"), it.getString("artist"), it.getString("art"), it.getLong("ms").toULong())
                },
                retentionSecs = o.optLong("secs", -1L).takeIf { it >= 0 },
                highQuality = o.optBoolean("hq"), fullSize = o.optBoolean("full"),
                hold = o.optString("hold").let { h -> Hold.entries.firstOrNull { it.name == h } },
            )
        }.getOrNull()
    }
}

/** When the service that keeps Haven going for a post is over. */
object PostingEnd {
    enum class State { GO_ON, DONE, NOBODY_THERE, NEEDS_AUTHOR }

    /** With nothing answering, and with a relay that answers but takes nothing for a very long time. */
    const val PATIENCE_MS = 90_000L
    const val STUCK_MS = 15 * 60_000L

    /**
     * [preparing] posts still being made ready, [held] ones waiting for their author, [files] and [events] still to upload
     * in circles that have a relay. [silentMs] since any of it moved, [answering]: a relay can be reached.
     */
    fun now(preparing: Int, held: Int, files: Int, events: Int, silentMs: Long, answering: Boolean, open: Boolean): State = when {
        preparing == 0 && files == 0 && events == 0 -> if (held > 0) State.NEEDS_AUTHOR else State.DONE
        preparing > 0 || open -> State.GO_ON
        silentMs >= (if (answering) STUCK_MS else PATIENCE_MS) -> State.NOBODY_THERE
        else -> State.GO_ON
    }

    /** 0…1 for the notification: compressing is the first half when there are videos, uploading the rest. */
    fun fraction(compressing: Float?, hadVideos: Boolean, filesLeft: Int, filesTotal: Int): Float {
        val sent = if (filesTotal <= 0) 0f else (filesTotal - filesLeft).coerceIn(0, filesTotal).toFloat() / filesTotal
        if (compressing != null) return 0.5f * compressing.coerceIn(0f, 1f)
        return if (hadVideos) 0.5f + 0.5f * sent else sent
    }
}

/**
 * A long video is made smaller in pieces, each kept when it is done, so that whatever stops the work costs one piece and
 * not the whole video. Apple `VideoPieces` parity.
 */
data class VideoPieces(val sourceBytes: Long, val seconds: Double, val attempt: Int, val ask: Int, val finished: Set<Int> = emptySet(),
                       /** Made for the finer look ([VideoLook.HIGH]). */
                       val high: Boolean = false) {
    val cuts: List<Pair<Double, Double>> get() = cut(seconds)
    val next: Int? get() = cuts.indices.firstOrNull { it !in finished }

    /** Pieces of another file, made for the other look, or of a version that cut differently, are no use. */
    fun fits(bytes: Long, secs: Double, high: Boolean = false): Boolean =
        sourceBytes == bytes && this.high == high && kotlin.math.abs(seconds - secs) < 0.01 && attempt >= 1 && ask > 0 && finished.all { it in cuts.indices }

    fun toJson(): String = JSONObject().put("bytes", sourceBytes).put("seconds", seconds).put("attempt", attempt).put("ask", ask).put("high", high)
        .put("finished", JSONArray(finished.sorted())).toString()

    companion object {
        const val PIECE_SECONDS = 10.0
        /** Shorter clips are done before it matters. */
        const val FROM_SECONDS = 14.0

        /** Start and end of each, in seconds. A short rest joins the one before it. */
        fun cut(seconds: Double): List<Pair<Double, Double>> {
            if (!seconds.isFinite() || seconds <= 0) return emptyList()
            val n = maxOf(1, (seconds / PIECE_SECONDS).toInt() + if (seconds % PIECE_SECONDS >= 3) 1 else 0)
            return (0 until n).map { it * PIECE_SECONDS to if (it == n - 1) seconds else (it + 1) * PIECE_SECONDS }
        }

        fun fromJson(s: String): VideoPieces? = runCatching {
            val o = JSONObject(s); val f = o.getJSONArray("finished")
            VideoPieces(o.getLong("bytes"), o.getDouble("seconds"), o.getInt("attempt"), o.getInt("ask"),
                (0 until f.length()).map(f::getInt).toSet(), o.optBoolean("high"))
        }.getOrNull()
    }
}

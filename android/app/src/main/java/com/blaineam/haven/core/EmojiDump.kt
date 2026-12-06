package com.blaineam.haven.core

import org.json.JSONArray
import org.json.JSONObject

/** The QA dump's `emoji` section (shape fixed by docs/GIFS-AND-CUSTOM-EMOJI.md "Soren QA coverage"). */
object EmojiDump {
    /** Count wire tokens in rendered texts: resolved = the circle can draw it, unresolved = it would fall back to `:name:`. */
    fun inlineCounts(texts: List<Pair<String, String>>, resolves: (circleId: String, name: String, ref8: String) -> Boolean): Pair<Int, Int> {
        var ok = 0
        var bad = 0
        for ((circle, text) in texts) {
            for (seg in EmojiTokens.segments(text)) {
                if (seg is EmojiTokens.Seg.Emoji) if (resolves(circle, seg.name, seg.ref8)) ok++ else bad++
            }
        }
        return ok to bad
    }

    /** Distinct reaction chips by kind: plain emoji / custom / GIF. */
    fun chipCounts(reactions: List<String>): Triple<Int, Int, Int> {
        var e = 0; var c = 0; var g = 0
        for (r in reactions) when (EmojiTokens.parseReaction(r)) {
            is ReactionKind.Custom -> c++
            is ReactionKind.Gif -> g++
            is ReactionKind.Unicode -> e++
            null -> {}
        }
        return Triple(e, c, g)
    }

    fun section(
        circleSet: Collection<CircleEmojiEntry>,
        texts: List<Pair<String, String>>,
        reactions: List<String>,
        resolves: (String, String, String) -> Boolean,
        motion: JSONObject,
        lastGif: JSONObject,
        lastOp: JSONObject,
        relayPacks: JSONArray = JSONArray(),
    ): JSONObject {
        val (ok, bad) = inlineCounts(texts, resolves)
        val (e, c, g) = chipCounts(reactions)
        return JSONObject()
            .put("circle_set", JSONArray(circleSet.distinctBy { it.name to it.contentRef }.map {
                JSONObject().put("name", it.name).put("ref", it.contentRef).put("animated", it.animated).put("bytes", it.bytes)
            }))
            .put("inline", JSONObject().put("resolved", ok).put("unresolved", bad))
            .put("reaction_chips", JSONObject().put("emoji", e).put("custom", c).put("gif", g))
            .put("motion", motion)
            .put("last_gif", lastGif)
            .put("last_op", lastOp)
            .put("relay_packs", relayPacks)
    }
}

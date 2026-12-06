package com.blaineam.haven.core

import org.json.JSONArray
import org.json.JSONObject

/**
 * The relay-pack cache's rules as a pure state machine (docs/GIFS-AND-CUSTOM-EMOJI.md "Relay packs"):
 *
 *  - A manifest that VERIFIED replaces the pack only if its revision is not older (a replayed old
 *    manifest is refused); an entry the new one dropped is gone ("removal").
 *  - A manifest that FAILED verification (bad signature, wrong id) changes nothing visible: the LAST
 *    GOOD pack stays, `verified` goes false and `rejected` counts it.
 *  - An image is drawable unless its bytes were fetched and did NOT hash to the signed ref. An image
 *    not fetched yet is simply unknown (nothing to draw); `image_ok` is true only after a match.
 *  - A pack the relay's index no longer lists is dropped.
 */
class RelayPackLedger {
    class PackState(val relay: String, val id: String) {
        var name: String = ""
        var rev: Long = 0
        var verified: Boolean = false
        var rejected: Int = 0
        var entries: List<CircleEmojiEntry> = emptyList()
        /** ref → bytes matched (true) / did NOT match (false). Absent = not checked. */
        val images = HashMap<String, Boolean>()
        var hasGood: Boolean = false
    }

    private val packs = LinkedHashMap<String, PackState>()   // key = relay|id

    private fun key(relay: String, id: String) = "$relay|$id"

    @Synchronized fun manifestVerified(relay: String, id: String, name: String, rev: Long, entries: List<CircleEmojiEntry>): Boolean {
        val p = packs.getOrPut(key(relay, id)) { PackState(relay, id) }
        if (p.hasGood && rev < p.rev) { p.rejected++; p.verified = false; return false }   // replayed older manifest
        p.name = name; p.rev = rev; p.entries = entries; p.verified = true; p.hasGood = true
        p.images.keys.retainAll(entries.map { it.contentRef }.toSet())                      // removed entries forget their image state
        return true
    }

    @Synchronized fun manifestRejected(relay: String, id: String) {
        val p = packs.getOrPut(key(relay, id)) { PackState(relay, id) }
        p.rejected++; p.verified = false
    }

    @Synchronized fun imageChecked(id: String, ref: String, ok: Boolean) {
        for (p in packs.values) if (p.id == id && p.entries.any { it.contentRef == ref }) p.images[ref] = ok
    }

    /** The relay's index is [presentIds]: any pack of [relay] not listed is removed. */
    @Synchronized fun retainOnly(relay: String, presentIds: Collection<String>) {
        packs.keys.removeAll { k -> val p = packs[k]!!; p.relay == relay && p.id !in presentIds }
    }

    @Synchronized fun packs(): List<PackState> = packs.values.toList()

    /** Entries that may be drawn: every one of every good pack except those whose image failed its hash. */
    @Synchronized fun usableEntries(): List<CircleEmojiEntry> =
        packs.values.filter { it.hasGood }.flatMap { p -> p.entries.filter { p.images[it.contentRef] != false } }

    @Synchronized fun imageFailed(id: String, ref: String): Boolean =
        packs.values.any { it.id == id && it.images[ref] == false }

    @Synchronized fun clear() = packs.clear()

    /** QA dump `emoji.relay_packs`. */
    @Synchronized fun snapshot(): JSONArray = JSONArray(packs.values.map { p ->
        JSONObject().put("relay", p.relay).put("id", p.id).put("name", p.name).put("rev", p.rev)
            .put("verified", p.verified).put("rejected", p.rejected)
            .put("entries", JSONArray(p.entries.map {
                JSONObject().put("name", it.name).put("ref", it.contentRef).put("animated", it.animated)
                    .put("image_ok", p.images[it.contentRef] == true)
            }))
    })
}

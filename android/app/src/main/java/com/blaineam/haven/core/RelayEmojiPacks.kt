package com.blaineam.haven.core

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Read-only emoji packs a relay's operator curates (docs/GIFS-AND-CUSTOM-EMOJI.md "Relay packs").
 * Read through the SAME signed relay GET the media fetch uses ([HavenNet.relayHttpGet] — a request
 * signed by this device's node key, authorized by circle membership; never a raw bearer):
 *
 *   GET haven/emoji/index            → {"packs":["<id>"]}
 *   GET haven/emoji/<id>             → signed manifest   (verified by the shared core: signature + caps)
 *   GET haven/emoji/<id>.img/<ref>   → image bytes, ref = BLAKE3 hex (public, unsealed) — checked
 *                                      against the ref before it is stored or drawn
 *
 * What is believed lives in [RelayPackLedger] (last-good wins, a replay or tamper only bumps a
 * counter, a bad image is never drawn). Manifests and images are cached on disk, so packs show offline.
 */
object RelayEmojiPacks {
    private const val POLL_MS = 15 * 60_000L
    private const val PREFETCH_IMAGES = 64
    private lateinit var dir: File
    private val ledger = RelayPackLedger()
    @Volatile private var lastPollMs = 0L
    @Volatile private var polling = false
    val version = androidx.compose.runtime.mutableIntStateOf(0)

    fun init(context: Context) {
        dir = File(context.filesDir, "relay-emoji").apply { mkdirs() }
        // Offline-first: whatever verified last time is available at once.
        loadCached()
        version.intValue++
    }

    fun entries(): List<CircleEmojiEntry> = ledger.usableEntries()
    fun packs(): List<RelayPackLedger.PackState> = ledger.packs().filter { it.hasGood }

    /** Poll the relays at most every 15 minutes (or now, when [force]). Blocking — call off main. */
    fun refreshIfStale(force: Boolean = false) {
        val now = System.currentTimeMillis()
        if (!::dir.isInitialized || polling || (!force && now - lastPollMs < POLL_MS)) return
        polling = true
        try {
            lastPollMs = now
            var changed = false
            for ((hex, bases, _) in HavenNet.relayHttpTargets()) {
                val ids = fetchIndex(hex) ?: continue
                ledger.retainOnly(hex, ids)
                for (id in ids) {
                    val raw = fetch(hex, "haven/emoji/$id") ?: continue
                    val v = runCatching { uniffi.haven_ffi.emojiVerifyRelayPack(raw, id) }.getOrNull()
                    if (v == null) { ledger.manifestRejected(hex, id); changed = true; continue }
                    if (ledger.manifestVerified(hex, id, v.name, v.rev.toLong(), v.entries.map(::toEntry))) {
                        writeQuietly(File(dir, "$id.json"), raw)   // only a GOOD manifest overwrites the cache
                    }
                    changed = true
                }
            }
            if (changed) { CircleEmojiStore.invalidate(); version.intValue++ }
            prefetchImages()
        } finally { polling = false }
    }

    /** Fetch and hash-check a handful of images up front, so the QA dump (and the Custom tab) show them verified. */
    private fun prefetchImages() {
        var n = 0
        for (p in ledger.packs().filter { it.hasGood }) for (e in p.entries) {
            if (n >= PREFETCH_IMAGES) return
            if (p.images[e.contentRef] == true) continue
            n++
            imageBytes(e)
        }
    }

    private fun toEntry(e: uniffi.haven_ffi.CircleEmojiFfi) = CircleEmojiEntry(
        e.name, e.contentRef, e.animated, e.w.toInt(), e.h.toInt(), e.bytes.toLong(), e.author, e.token)

    private fun fetch(relayHex: String, key: String): ByteArray? {
        val (_, bases, token) = HavenNet.relayHttpTargets().firstOrNull { it.first == relayHex } ?: return null
        for (b in bases) {
            val r = HavenNet.relayHttpGet(b, token, key).getOrNull()
            if (r != null) return r
        }
        return null
    }

    private fun fetchIndex(relayHex: String): List<String>? {
        val raw = fetch(relayHex, "haven/emoji/index") ?: return null
        return runCatching {
            val a = JSONObject(String(raw)).getJSONArray("packs")
            (0 until a.length()).map { a.getString(it) }.filter { it.length in 8..64 && it.all { c -> c.isLetterOrDigit() } }
        }.getOrNull()
    }

    private fun loadCached() {
        (dir.listFiles { f -> f.name.endsWith(".json") } ?: emptyArray()).forEach { f ->
            val id = f.name.removeSuffix(".json")
            val v = runCatching { uniffi.haven_ffi.emojiVerifyRelayPack(f.readBytes(), id) }.getOrNull() ?: return@forEach
            ledger.manifestVerified("", id, v.name, v.rev.toLong(), v.entries.map(::toEntry))
        }
    }

    /** The image for a relay-pack entry: disk cache, else fetched from a relay and CHECKED against its
     *  content ref before it is stored or drawn. A mismatch marks the entry failed (never drawn);
     *  an unreachable relay leaves it unknown. Blocking — call off main. */
    fun imageBytes(entry: CircleEmojiEntry): ByteArray? {
        if (!::dir.isInitialized || ledger.imageFailed(entry.author, entry.contentRef)) return null
        val f = File(File(dir, "img").apply { mkdirs() }, entry.contentRef.filter { it.isLetterOrDigit() })
        if (f.exists()) { ledger.imageChecked(entry.author, entry.contentRef, true); return f.readBytes() }
        var sawBytes = false
        for ((hex, _, _) in HavenNet.relayHttpTargets()) {
            val bytes = fetch(hex, "haven/emoji/${entry.author}.img/${entry.contentRef}") ?: continue
            sawBytes = true
            if (runCatching { uniffi.haven_ffi.emojiImageMatches(bytes, entry.contentRef) }.getOrDefault(false)) {
                writeQuietly(f, bytes)
                ledger.imageChecked(entry.author, entry.contentRef, true)
                return bytes
            }
        }
        if (sawBytes) ledger.imageChecked(entry.author, entry.contentRef, false)
        return null
    }

    fun isRelayEntry(e: CircleEmojiEntry): Boolean =
        ledger.packs().any { p -> p.id == e.author && p.entries.any { it.contentRef == e.contentRef } }

    private fun writeQuietly(f: File, bytes: ByteArray) {
        try { f.writeBytes(bytes) } catch (_: java.io.IOException) { /* cache only — it refetches */ }
    }

    /** QA dump `emoji.relay_packs`. */
    fun qaSnapshot(): JSONArray = ledger.snapshot()
}

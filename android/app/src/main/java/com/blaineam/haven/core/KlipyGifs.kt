package com.blaineam.haven.core

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.blaineam.haven.BuildConfig
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * Klipy GIFs, device-local state and the network (docs/KLIPY-GIFS.md).
 *
 * CONSENT. Loading or searching contacts Klipy, which then sees this device's IP address and what was
 * searched or viewed. Nothing contacts Klipy until the person accepts the one-time consent dialog, and the
 * decision lives ONLY in the app-private, backup-excluded preferences file `klipy_gifs` (not `haven.*`; the
 * backup allowlist in res/xml/data_extraction_rules.xml covers `files/backup/` only). It is never synced,
 * never sent in a frame or to a relay, and never part of a backup. [decision]: null = never asked,
 * true = on, false = off (Settings switch, or "Not now").
 *
 * ATTACHED, NOT LINKED. A GIF picked in the search is loaded once, here, and stored like any other attached GIF
 * ([attach]): encrypted, and whoever gets it never contacts Klipy. Haven used to send a link instead; those in a
 * conversation are still cards. Apart from the attachment nothing from Klipy is kept: responses and media go through
 * [get], which disables every cache, and live in memory for as long as something on screen shows them.
 */
object KlipyGifs {
    private const val PREFS = "klipy_gifs"
    private const val KEY_ON = "on"
    private const val MAX_MEDIA_BYTES = 16 * 1024 * 1024   // the attachment limit (EmojiCaps.GIF_COMMENT_BYTES)
    private const val MAX_JSON_BYTES = 2 * 1024 * 1024

    private var prefs: android.content.SharedPreferences? = null
    private var state by mutableStateOf<Boolean?>(null)

    /** null = never asked, true = on, false = off. Compose-observable. */
    val decision: Boolean? get() = state
    val isOn: Boolean get() = state == true

    /** The Klipy app key from the build (env KLIPY_APP_KEY or local.properties klipy.appKey); empty hides search. */
    internal val appKey: String get() = BuildConfig.KLIPY_APP_KEY

    /** The composer's "GIF search (Klipy)" action: needs a key in the build and must not be switched off. */
    val searchAvailable: Boolean get() = appKey.isNotEmpty() && state != false

    fun init(context: Context) {
        val p = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs = p
        state = if (p.contains(KEY_ON)) p.getBoolean(KEY_ON, false) else null
    }

    fun setOn(value: Boolean) {
        state = value
        prefs?.edit()?.putBoolean(KEY_ON, value)?.apply()
    }

    /** Result of a Klipy request. [bytes] is null on any failure (offline, non-200, redirect, oversize, bad url). */
    private fun get(url: String, limit: Int): ByteArray? {
        var conn: HttpURLConnection? = null
        return try {
            conn = URL(url).openConnection() as HttpURLConnection
            conn.useCaches = false
            conn.instanceFollowRedirects = false   // a redirect could leave the allowlist
            conn.connectTimeout = 10_000
            conn.readTimeout = 15_000
            conn.requestMethod = "GET"
            conn.setRequestProperty("Cache-Control", "no-store")
            if (conn.responseCode != 200) return null
            val out = ByteArrayOutputStream()
            conn.inputStream.use { ins ->
                val buf = ByteArray(16 * 1024)
                while (true) {
                    val n = ins.read(buf)
                    if (n < 0) break
                    if (out.size() + n > limit) return null
                    out.write(buf, 0, n)
                }
            }
            out.toByteArray()
        } catch (_: Exception) { null } finally { conn?.disconnect() }
    }

    /** GIF/WebP bytes from an allowlisted Klipy media url, in memory only. Call off main, and only once consent is on. */
    fun fetchMedia(url: String): ByteArray? = if (isOn && KlipyLink.isFetchable(url)) get(url, MAX_MEDIA_BYTES) else null

    /** The picked GIF, stored for [circleId] as an attachment. Call off main. */
    fun attach(circleId: String, item: KlipyLink.Item): Ingest =
        KlipyLink.attach(item.sources, ::fetchMedia) { EmojiLibrary.stageForAttachment(circleId, it, untouched = true) }

    /** Cards load by themselves: accepted, and GIFs play automatically (Reduce Motion and the savers say no). */
    val loadsItself: Boolean get() = isOn && MotionPrefs.effective() == MotionSetting.AUTO

    /** One page of search (non-blank [query]) or trending (blank). Call off main, and only once consent is on. */
    fun fetchPage(query: String, page: Int): KlipyLink.Page? {
        if (!isOn || appKey.isEmpty()) return null
        val body = get(KlipyLink.apiUrl(appKey, query, page), MAX_JSON_BYTES) ?: return null
        return KlipyLink.parsePage(body.toString(Charsets.UTF_8))
    }
}

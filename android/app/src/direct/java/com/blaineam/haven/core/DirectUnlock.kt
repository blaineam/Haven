package com.blaineam.haven.core

import android.content.Context
import com.blaineam.haven.BuildConfig
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import org.json.JSONObject

/**
 * Direct (sideload / self-hosted) distribution: Plus unlocks with a licence code from the Licensing service.
 * The code is redeemed once (`POST /v1/claim`), the signed licence is stored on this device, and from then on it
 * is verified OFFLINE against the public keys pinned in the build (docs/licensing-endpoints.json, test|live).
 * A short-lived licence is refreshed in the background; a failed refresh never locks anyone out before
 * expiry plus a 7 day grace. Nothing here reaches the relay or any Haven frame (docs/PAID-TIER.md hard rule):
 * the only network call is to the Licensing service, and only when the owner redeems or refreshes.
 */
object DirectUnlock {
    const val AVAILABLE = true
    private const val PREFS = "plus_licence"        // not `haven.*`; app-private, excluded from backup
    private const val KEY_LICENCE = "licence"
    private const val KEY_INSTALL = "install_id"
    private const val REFRESH_WITHIN_SECONDS = 5L * 24 * 3600

    enum class Outcome { ACTIVATED, INVALID_CODE, NOT_ENTITLED, INSTALL_LIMIT, OFFLINE, REJECTED }

    private val keys: List<ByteArray> get() = HavenLicence.parseKeys(BuildConfig.LICENSING_KEYS)
    private fun now() = System.currentTimeMillis() / 1000

    fun init(context: Context) {
        val app = context.applicationContext
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val token = p.getString(KEY_LICENCE, null) ?: return
        val r = HavenLicence.verify(token, keys, now())
        Entitlement.setLicensed(r.unlocked)
        val c = (r as? LicenceResult.Active)?.claims ?: (r as? LicenceResult.Grace)?.claims
        if (c != null && c.expires != 0L && c.expires - now() < REFRESH_WITHIN_SECONDS) {
            Thread { runCatching { refresh(app, token) } }.apply { isDaemon = true }.start()
        }
    }

    /** Redeem [rawCode]. Blocking network: call off the main thread. */
    fun activate(context: Context, rawCode: String): Outcome {
        val code = rawCode.trim().uppercase()
        if (!Regex("^[A-Z0-9]{4}-[A-Z0-9]{4}$").matches(code)) return Outcome.INVALID_CODE
        val app = context.applicationContext
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val install = p.getString(KEY_INSTALL, null) ?: UUID.randomUUID().toString().also { p.edit().putString(KEY_INSTALL, it).apply() }
        val body = JSONObject().put("code", code).put("app", HavenLicence.APP).put("install_id", install).put("label", "Haven Android")
        val (status, text) = post("/v1/claim", body.toString(), null) ?: return Outcome.OFFLINE
        val err = runCatching { JSONObject(text).optString("error") }.getOrDefault("")
        if (status != 200) return when {
            status == 404 || err == "invalid_code" -> Outcome.INVALID_CODE
            err == "install_limit" -> Outcome.INSTALL_LIMIT
            err == "not_entitled" -> Outcome.NOT_ENTITLED
            else -> Outcome.REJECTED
        }
        return store(app, runCatching { JSONObject(text).optString("licence") }.getOrDefault(""))
    }

    private fun refresh(app: Context, token: String) {
        val (status, text) = post("/v1/licence/refresh", JSONObject().put("app", HavenLicence.APP).toString(), token) ?: return
        if (status == 200) store(app, runCatching { JSONObject(text).optString("licence") }.getOrDefault(""))
    }

    /** Verify first, then keep: a licence that does not verify against the pinned keys is never stored. */
    private fun store(app: Context, token: String): Outcome {
        if (!HavenLicence.verify(token, keys, now()).unlocked) return Outcome.REJECTED
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_LICENCE, token).apply()
        Entitlement.setLicensed(true)
        return Outcome.ACTIVATED
    }

    /** (status, body) or null when the network is unreachable. No redirects, no cache, small bodies only. */
    private fun post(path: String, json: String, bearer: String?): Pair<Int, String>? {
        var conn: HttpURLConnection? = null
        return try {
            conn = URL(BuildConfig.LICENSING_BASE_URL + path).openConnection() as HttpURLConnection
            conn.useCaches = false
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 10_000
            conn.readTimeout = 15_000
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.setRequestProperty("Content-Type", "application/json")
            if (bearer != null) conn.setRequestProperty("Authorization", "Bearer $bearer")
            conn.outputStream.use { it.write(json.toByteArray()) }
            val code = conn.responseCode
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val out = ByteArrayOutputStream()
            stream?.use { s ->
                val buf = ByteArray(4096)
                while (true) { val n = s.read(buf); if (n < 0) break; if (out.size() + n > 64 * 1024) return code to ""; out.write(buf, 0, n) }
            }
            code to out.toString(Charsets.UTF_8.name())
        } catch (_: java.io.IOException) { null } finally { conn?.disconnect() }
    }
}

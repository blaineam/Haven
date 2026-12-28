package com.blaineam.haven.core

import android.content.Context
import com.blaineam.haven.BuildConfig
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import org.json.JSONObject

/**
 * Direct (sideload / self-hosted) distribution: Plus is bought on Stripe's page through the Licensing service
 * (`POST /v1/checkout`, then `POST /v1/claim` with the session) or unlocked with a licence code. The signed licence is stored on this device, and from then on it
 * is verified OFFLINE against the public keys pinned in the build (docs/licensing-endpoints.json, test|live).
 * A short-lived licence is refreshed in the background; a failed refresh never locks anyone out before
 * expiry plus a 7 day grace. Nothing here reaches the relay or any Haven frame (docs/PAID-TIER.md hard rule):
 * the only network call is to the Licensing service, and only when the owner buys, redeems or refreshes.
 */
object DirectUnlock {
    const val AVAILABLE = true
    private const val PREFS = "plus_licence"        // not `haven.*`; app-private, excluded from backup
    private const val KEY_LICENCE = "licence"
    private const val KEY_INSTALL = "install_id"
    private const val KEY_SESSION = "checkout"      // a started checkout, kept until it is claimed so a paid one is never lost
    private const val REFRESH_WITHIN_SECONDS = 5L * 24 * 3600
    private const val PRODUCT = "haven"
    /** Where Stripe sends people afterwards. The app claims the checkout itself, so the page needs no code. */
    private const val RETURN_URL = "https://wemiller.com/apps/haven/"

    enum class Outcome { ACTIVATED, INVALID_CODE, NOT_ENTITLED, INSTALL_LIMIT, OFFLINE, REJECTED, PENDING }
    enum class Plan(val id: String) { YEARLY("plus-yearly"), ONCE("plus-lifetime") }

    private val keys: List<ByteArray> get() = HavenLicence.parseKeys(BuildConfig.LICENSING_KEYS)
    private fun now() = System.currentTimeMillis() / 1000

    fun init(context: Context) {
        val app = context.applicationContext
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val token = p.getString(KEY_LICENCE, null)
        if (token == null) {
            // Paid in the browser and closed the app before coming back: pick it up now.
            if (p.contains(KEY_SESSION)) Thread { runCatching { claimCheckout(app) } }.apply { isDaemon = true }.start()
            return
        }
        val r = HavenLicence.verify(token, keys, now())
        Entitlement.setLicensed(r.unlocked)
        val c = (r as? LicenceResult.Active)?.claims ?: (r as? LicenceResult.Grace)?.claims
        if (c != null && c.expires != 0L && c.expires - now() < REFRESH_WITHIN_SECONDS) {
            Thread { runCatching { refresh(app, token) } }.apply { isDaemon = true }.start()
        }
    }

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private fun installId(context: Context): String {
        val p = prefs(context)
        return p.getString(KEY_INSTALL, null) ?: UUID.randomUUID().toString().also { p.edit().putString(KEY_INSTALL, it).apply() }
    }

    /** A checkout was started here and not claimed yet. */
    fun hasCheckout(context: Context): Boolean = prefs(context).contains(KEY_SESSION)

    /** Start paying for [plan]: the address of Stripe's page (which shows the price), or null when it could not be started.
     *  Blocking network: call off the main thread. */
    fun startCheckout(context: Context, plan: Plan): String? {
        val body = JSONObject().put("product", PRODUCT).put("plan", plan.id).put("success_url", RETURN_URL).put("cancel_url", RETURN_URL)
        val (status, text) = post("/v1/checkout", body.toString(), null) ?: return null
        val (url, session) = checkoutFrom(status, text) ?: return null
        prefs(context).edit().putString(KEY_SESSION, session).apply()
        return url
    }

    /** (page, session) of a started checkout. Only a Stripe page is ever opened. */
    internal fun checkoutFrom(status: Int, text: String): Pair<String, String>? {
        if (status != 200) return null
        val o = runCatching { JSONObject(text) }.getOrNull() ?: return null
        val url = o.optString("url"); val session = o.optString("session_id")
        val host = runCatching { URL(url) }.getOrNull()?.takeIf { it.protocol == "https" }?.host ?: return null
        if (session.isEmpty() || (host != "stripe.com" && !host.endsWith(".stripe.com"))) return null
        return url to session
    }

    /** Turn the checkout started here into a licence once Stripe has confirmed it. Blocking network. */
    fun claimCheckout(context: Context): Outcome {
        val app = context.applicationContext
        val session = prefs(app).getString(KEY_SESSION, null) ?: return Outcome.REJECTED
        val body = JSONObject().put("session_id", session).put("app", HavenLicence.APP).put("install_id", installId(app)).put("label", "Haven Android")
        val (status, text) = post("/v1/claim", body.toString(), null) ?: return Outcome.OFFLINE
        if (status == 202) return Outcome.PENDING
        if (status != 200) {
            val err = runCatching { JSONObject(text).optString("error") }.getOrDefault("")
            if (status == 404) prefs(app).edit().remove(KEY_SESSION).apply()   // the service no longer knows it (a week old, never paid)
            return if (err == "install_limit") Outcome.INSTALL_LIMIT else Outcome.PENDING
        }
        val out = store(app, runCatching { JSONObject(text).optString("licence") }.getOrDefault(""))
        if (out == Outcome.ACTIVATED) prefs(app).edit().remove(KEY_SESSION).apply()
        return out
    }

    /** Redeem [rawCode]. Blocking network: call off the main thread. */
    fun activate(context: Context, rawCode: String): Outcome {
        val code = rawCode.trim().uppercase()
        if (!Regex("^[A-Z0-9]{4}-[A-Z0-9]{4}$").matches(code)) return Outcome.INVALID_CODE
        val app = context.applicationContext
        val body = JSONObject().put("code", code).put("app", HavenLicence.APP).put("install_id", installId(app)).put("label", "Haven Android")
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

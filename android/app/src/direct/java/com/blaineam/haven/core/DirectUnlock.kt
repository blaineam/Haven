package com.blaineam.haven.core

import android.content.Context
import android.content.SharedPreferences
import android.os.SystemClock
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
 * the only network calls are to the Licensing service, when the owner buys or redeems, and while a purchase or a licence is
 * kept here (to pick it up, renew it, and read the public list of withdrawn licences). An install with neither never calls it.
 */
object DirectUnlock {
    const val AVAILABLE = true
    private const val PREFS = "plus_licence"        // not `haven.*`; app-private, excluded from backup
    private const val KEY_LICENCE = "licence"
    private const val KEY_INSTALL = "install_id"
    // The started checkouts, one session a line and oldest first, kept until they are claimed so a paid one is never lost.
    private const val KEY_SESSION = "checkout"
    private const val KEEP_SESSIONS = 5
    private const val KEY_REVOKED = "revocations"           // the newest signed list of withdrawn licences
    private const val KEY_REVOKED_AT = "revocations_at"     // when it was last asked for
    private const val DAY_SECONDS = 24L * 3600
    private const val REFRESH_WITHIN_SECONDS = 5 * DAY_SECONDS
    private const val REFRESH_UNTIL_SECONDS = 30 * DAY_SECONDS   // past its date, the service trades a licence for this long
    private const val SYNC_EVERY_MS = 6L * 3600 * 1000
    private const val CLAIM_AGAIN_MS = 15_000L
    private const val PRODUCT = "haven"
    /** Where Stripe sends people afterwards. The app claims the checkout itself, so the page needs no code. */
    private const val RETURN_URL = "https://wemiller.com/apps/haven/"

    enum class Outcome { ACTIVATED, INVALID_CODE, NOT_ENTITLED, INSTALL_LIMIT, OFFLINE, REJECTED, PENDING }
    enum class Plan(val id: String) { YEARLY("plus-yearly"), ONCE("plus-lifetime") }

    private val keys: List<ByteArray> get() = HavenLicence.parseKeys(BuildConfig.LICENSING_KEYS)
    private fun now() = System.currentTimeMillis() / 1000

    @Volatile private var lastSync = 0L

    fun init(context: Context) {
        val app = context.applicationContext
        if (prefs(app).contains(KEY_LICENCE)) recheck(app)
        sync(app)
    }

    /** Haven is on screen again: pick up a purchase paid in the browser, and otherwise look after the licence every six hours. */
    fun resumed(context: Context) {
        val app = context.applicationContext
        val wait = if (hasCheckout(app) && !Entitlement.isPlus) CLAIM_AGAIN_MS else SYNC_EVERY_MS
        if (SystemClock.elapsedRealtime() - lastSync >= wait) sync(app)
    }

    /** In the background: claim what was paid meanwhile, then look after the licence. With neither kept here, nothing is asked. */
    private fun sync(app: Context) {
        val p = prefs(app)
        if (!p.contains(KEY_SESSION) && !p.contains(KEY_LICENCE)) return
        lastSync = SystemClock.elapsedRealtime()
        Thread {
            runCatching { if (hasCheckout(app)) claimCheckout(app) }
            runCatching { maintain(app) }
        }.apply { isDaemon = true }.start()
    }

    /** Read the list of withdrawn licences (once a day) and refresh a licence near its date or past it. A failure changes nothing. */
    private fun maintain(app: Context) {
        val p = prefs(app)
        val token = p.getString(KEY_LICENCE, null) ?: return
        // Read as of time 0: what the licence says matters here, not whether it still unlocks.
        val c = HavenLicence.verify(token, keys, 0).claimsOrNull ?: return
        if (stillServed(c.expires, now()) && revocationsDue(p.getLong(KEY_REVOKED_AT, 0), now())) fetchRevocations(p)
        if (refreshDue(c.expires, now()) && c.id !in revoked(p)) refresh(app, token)
        recheck(app)
    }

    private fun recheck(app: Context) {
        val p = prefs(app)
        val token = p.getString(KEY_LICENCE, null)
        Entitlement.setLicensed(token != null && HavenLicence.verify(token, keys, now(), revoked(p)).unlocked)
    }

    /** Only a licence with a date, close to it, or past it for as long as the service helps. */
    internal fun refreshDue(expires: Long, now: Long): Boolean =
        expires != 0L && expires - now < REFRESH_WITHIN_SECONDS && stillServed(expires, now)
    internal fun stillServed(expires: Long, now: Long): Boolean = expires == 0L || now - expires <= REFRESH_UNTIL_SECONDS
    /** At most once a day, however often the app starts. A clock that went back does not put it off. */
    internal fun revocationsDue(last: Long, now: Long): Boolean = now !in last until last + DAY_SECONDS

    /** The list kept here. Its signature is checked each time; none, or a changed one, withdraws nothing. */
    private fun revocations(p: SharedPreferences): HavenRevocations? =
        p.getString(KEY_REVOKED, null)?.let { HavenLicence.revocations(it, keys) }
    private fun revoked(p: SharedPreferences): Set<String> = revocations(p)?.ids.orEmpty()

    /** The public list, the same for everyone; nothing about this install is sent. */
    private fun fetchRevocations(p: SharedPreferences) {
        val (status, text) = call("/v1/revocations/$PRODUCT", null, null, 1024 * 1024) ?: return
        val list = (if (status == 200) HavenLicence.revocations(text, keys) else null) ?: return
        val edit = p.edit().putLong(KEY_REVOKED_AT, now())
        if (list.issued > (revocations(p)?.issued ?: 0)) edit.putString(KEY_REVOKED, text.trim())
        edit.apply()
    }

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    internal fun sessionsIn(text: String?): List<String> = text.orEmpty().lines().map { it.trim() }.filter { it.isNotEmpty() }
    private fun sessions(p: SharedPreferences) = sessionsIn(p.getString(KEY_SESSION, null))

    /** One change at a time: a claim and a new purchase may run together. */
    @Synchronized private fun editSessions(p: SharedPreferences, change: (List<String>) -> List<String>) {
        val all = change(sessions(p)).takeLast(KEEP_SESSIONS)
        val edit = p.edit()
        if (all.isEmpty()) edit.remove(KEY_SESSION) else edit.putString(KEY_SESSION, all.joinToString("\n"))
        edit.apply()
    }
    private fun installId(context: Context): String {
        val p = prefs(context)
        return p.getString(KEY_INSTALL, null) ?: UUID.randomUUID().toString().also { p.edit().putString(KEY_INSTALL, it).apply() }
    }

    /** A checkout was started here and not claimed yet. */
    fun hasCheckout(context: Context): Boolean = prefs(context).contains(KEY_SESSION)

    /** Start paying for [plan]: the address of Stripe's page (which shows the price), or null when it could not be started, or
     *  when an earlier checkout turned out to be paid (that one is picked up instead, and Plus is on).
     *  Blocking network: call off the main thread. */
    fun startCheckout(context: Context, plan: Plan): String? {
        if (hasCheckout(context) && claimCheckout(context) == Outcome.ACTIVATED) return null
        val body = JSONObject().put("product", PRODUCT).put("plan", plan.id).put("success_url", RETURN_URL).put("cancel_url", RETURN_URL)
        val (status, text) = post("/v1/checkout", body.toString(), null) ?: return null
        val (url, session) = checkoutFrom(status, text) ?: return null
        editSessions(prefs(context)) { it + session }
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

    /** Turn the checkouts started here into a licence once Stripe has confirmed one, oldest first. Blocking network. */
    fun claimCheckout(context: Context): Outcome {
        val app = context.applicationContext
        var answer: Outcome? = null
        for (session in sessions(prefs(app))) {
            answer = betterOf(answer, claim(app, session))
            if (!hasCheckout(app)) break   // bought once: nothing left to ask for
        }
        return answer ?: Outcome.REJECTED
    }

    /** Of two claims' answers: a licence over a refusal, and any other refusal over "not paid yet". */
    internal fun betterOf(a: Outcome?, b: Outcome): Outcome =
        if (a == Outcome.ACTIVATED || (a != null && b == Outcome.PENDING)) a else b

    /** A session is forgotten only once it became a licence, or the service no longer knows it. One bought once settles them all. */
    private fun claim(app: Context, session: String): Outcome {
        val p = prefs(app)
        val body = JSONObject().put("session_id", session).put("app", HavenLicence.APP).put("install_id", installId(app)).put("label", "Haven Android")
        val (status, text) = post("/v1/claim", body.toString(), null) ?: return Outcome.OFFLINE
        if (status == 202) return Outcome.PENDING
        if (status != 200) {
            val err = runCatching { JSONObject(text).optString("error") }.getOrDefault("")
            if (status == 404) editSessions(p) { it - session }   // the service no longer knows it (a week old, never paid)
            return if (err == "install_limit") Outcome.INSTALL_LIMIT else Outcome.PENDING
        }
        val token = runCatching { JSONObject(text).optString("licence") }.getOrDefault("")
        val expires = HavenLicence.verify(token, keys, now(), revoked(p)).claimsOrNull?.expires ?: return Outcome.REJECTED
        // A yearly licence never takes the place of one bought once.
        val held = p.getString(KEY_LICENCE, null)?.let { HavenLicence.verify(it, keys, now(), revoked(p)).claimsOrNull?.expires }
        if (expires == 0L || held != 0L) store(app, token)
        editSessions(p) { if (expires == 0L) emptyList() else it - session }
        return Outcome.ACTIVATED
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
        // Only in place of the licence it was traded for: another may have been entered meanwhile.
        if (status == 200 && prefs(app).getString(KEY_LICENCE, null) == token) store(app, runCatching { JSONObject(text).optString("licence") }.getOrDefault(""))
    }

    /** Verify first, then keep: a licence that does not verify against the pinned keys, or was withdrawn, is never stored. */
    private fun store(app: Context, token: String): Outcome {
        if (!HavenLicence.verify(token, keys, now(), revoked(prefs(app))).unlocked) return Outcome.REJECTED
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_LICENCE, token).apply()
        Entitlement.setLicensed(true)
        return Outcome.ACTIVATED
    }

    private fun post(path: String, json: String, bearer: String?): Pair<Int, String>? = call(path, json, bearer, 64 * 1024)

    /** (status, body) or null when the network is unreachable; a GET without [json]. No redirects, no cache, bodies up to [max] only. */
    private fun call(path: String, json: String?, bearer: String?, max: Int): Pair<Int, String>? {
        var conn: HttpURLConnection? = null
        return try {
            conn = URL(BuildConfig.LICENSING_BASE_URL + path).openConnection() as HttpURLConnection
            conn.useCaches = false
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 10_000
            conn.readTimeout = 15_000
            if (bearer != null) conn.setRequestProperty("Authorization", "Bearer $bearer")
            if (json != null) {
                conn.requestMethod = "POST"
                conn.doOutput = true
                conn.setRequestProperty("Content-Type", "application/json")
                conn.outputStream.use { it.write(json.toByteArray()) }
            }
            val code = conn.responseCode
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val out = ByteArrayOutputStream()
            stream?.use { s ->
                val buf = ByteArray(4096)
                while (true) { val n = s.read(buf); if (n < 0) break; if (out.size() + n > max) return code to ""; out.write(buf, 0, n) }
            }
            code to out.toString(Charsets.UTF_8.name())
        } catch (_: java.io.IOException) { null } finally { conn?.disconnect() }
    }
}

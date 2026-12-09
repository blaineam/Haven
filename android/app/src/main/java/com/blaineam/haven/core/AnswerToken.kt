package com.blaineam.haven.core

import android.content.Context
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * A random per-install secret carried inside the incoming-call notification's Answer action. The
 * launcher activity is exported, so any app on the phone can start it with the "answer call" extra;
 * only an intent that carries this token (which never leaves this app except inside our own
 * PendingIntent) is allowed to accept a ringing call.
 *
 * It is kept in private app storage (excluded from backups) rather than minted per process, so a
 * notification posted by an earlier process (the app was killed or updated while the call was still
 * ringing or the notification still showing) still answers when tapped. A reinstall or "clear data"
 * mints a new one, and a notification from before that is correctly refused.
 */
object AnswerToken {
    /** Where the token lives; the app uses private preferences, tests an in-memory store. */
    interface Store {
        fun read(): String?
        fun write(value: String)
    }

    private class PrefsStore(private val context: Context) : Store {
        private val prefs get() = context.getSharedPreferences("haven.answer", Context.MODE_PRIVATE)
        override fun read() = prefs.getString("token", null)
        override fun write(value: String) { prefs.edit().putString("token", value).commit() }
    }

    @Volatile private var store: Store? = null
    @Volatile private var cached: String? = null

    /** Wire the persistent store (from `Application.onCreate`, before any notification is built). */
    fun init(context: Context) = use(PrefsStore(context.applicationContext))

    /** Use `s` as the store (clears the in-memory copy so the stored value is read). */
    fun use(s: Store?) = synchronized(this) { store = s; cached = null }

    private fun valid(v: String?) = v != null && v.length == 32 && v.all { it in "0123456789abcdef" }

    private fun mint() = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }

    val value: String
        get() = cached ?: synchronized(this) {
            cached ?: (store?.read()?.takeIf(::valid) ?: mint().also { store?.write(it) }).also { cached = it }
        }

    fun accepts(candidate: String?): Boolean =
        candidate != null && MessageDigest.isEqual(candidate.toByteArray(), value.toByteArray())
}

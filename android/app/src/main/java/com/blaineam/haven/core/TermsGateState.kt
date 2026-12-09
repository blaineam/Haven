package com.blaineam.haven.core

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** The slice of key-value storage the gate needs (SharedPreferences in the app, a map in tests). */
interface TermsKv {
    fun getInt(key: String, default: Int): Int
    fun getLong(key: String, default: Long): Long
    fun putAcceptance(version: Int, atMillis: Long)
}

/**
 * Persisted, versioned acceptance. Records the accepted version and the time it was accepted (local
 * only). [accepted] is observable. The in-memory copy is deliberate: a gate whose agreement cannot be
 * written would otherwise re-appear forever (desktop hit exactly that), so agreeing always lets the
 * session through even if storage fails; the next launch asks again.
 */
class TermsGateState(
    private val kv: TermsKv,
    private val current: Int = TermsPolicy.CURRENT_VERSION,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private var memory = 0
    var accepted by mutableStateOf(TermsPolicy.isAccepted(kv.getInt(KEY_VERSION, 0), current))
        private set

    /** Epoch millis of the last acceptance, or 0. */
    fun acceptedAt(): Long = kv.getLong(KEY_AT, 0L)

    fun accept() {
        memory = current
        runCatching { kv.putAcceptance(current, clock()) }
        accepted = TermsPolicy.isAccepted(memory, current)
    }

    companion object {
        const val KEY_VERSION = "accepted_version"
        const val KEY_AT = "accepted_at"
        private const val PREFS = "haven.terms"
        @Volatile private var instance: TermsGateState? = null

        fun get(context: Context): TermsGateState = instance ?: synchronized(this) {
            instance ?: run {
                val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                TermsGateState(object : TermsKv {
                    override fun getInt(key: String, default: Int) = prefs.getInt(key, default)
                    override fun getLong(key: String, default: Long) = prefs.getLong(key, default)
                    override fun putAcceptance(version: Int, atMillis: Long) {
                        prefs.edit().putInt(KEY_VERSION, version).putLong(KEY_AT, atMillis).commit()
                    }
                })
            }.also { instance = it }
        }
    }
}

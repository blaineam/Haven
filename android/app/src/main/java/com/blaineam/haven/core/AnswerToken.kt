package com.blaineam.haven.core

import java.security.MessageDigest
import java.security.SecureRandom

/**
 * A random value minted once per process and carried inside the incoming-call notification's Answer
 * action. The launcher activity is exported, so any app on the phone can start it with the
 * "answer call" extra; only an intent that carries this token (which never leaves the process except
 * inside our own PendingIntent) is allowed to accept a ringing call.
 */
object AnswerToken {
    val value: String = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }

    fun accepts(candidate: String?): Boolean =
        candidate != null && MessageDigest.isEqual(candidate.toByteArray(), value.toByteArray())
}

package com.blaineam.haven.core

import java.io.File

/**
 * The one gate every media ref passes before it names a file on disk.
 *
 * A media ref arrives from other devices (posts, comments, media frames, relay listings) and
 * [LocalMedia] turns it into a filename. A ref is therefore untrusted input, and only a narrow shape
 * is accepted: a kind prefix (`img_`, `vid_`, `aud_`, `file_`, or the legacy `i:`, `v:`, `a:`)
 * followed by 1–128 characters of `[0-9A-Za-z_-]`, or a kindless lowercase sha-256 hex digest (the
 * pre-parity scheme, still in old posts). Anything else — a separator, a dot, a NUL,
 * an absolute path, an over-long string — is not a ref this device will ever store, so it is treated
 * as missing: lookups answer "not here", reads return nothing, writes and deletes do nothing. Nothing
 * throws, so a bad ref from a peer can never take a caller down with it.
 *
 * Same rule as the core's `media_ref_is_safe` and the Apple client, kept here as plain Kotlin so it
 * runs in JVM unit tests and before the engine is loaded. JVM-only, no Android types.
 */
object MediaRefSafety {
    const val MAX_BODY = 128
    private val PREFIXES = listOf("img_", "vid_", "aud_", "file_", "i:", "v:", "a:")

    /** True when [ref] has the shape of a media ref and so may name a file. */
    fun isSafe(ref: String?): Boolean {
        if (ref.isNullOrEmpty()) return false
        val prefix = PREFIXES.firstOrNull { ref.startsWith(it) } ?: return isSha256Hex(ref)
        return isSafeBody(ref.substring(prefix.length))
    }

    private fun isSha256Hex(s: String): Boolean = s.length == 64 && s.all { it in '0'..'9' || it in 'a'..'f' }

    private fun isSafeBody(body: String): Boolean =
        body.length in 1..MAX_BODY && body.all { c ->
            c in '0'..'9' || c in 'a'..'z' || c in 'A'..'Z' || c == '_' || c == '-'
        }

    /**
     * True when [name] is usable as a single file name inside a directory we own: non-empty, at most
     * 255 chars, no separator, no NUL, and not `.` / `..`. For names this device generated itself
     * (reassembly part names persisted across launches) rather than refs from the wire.
     */
    fun isSafeFileName(name: String?): Boolean {
        if (name.isNullOrEmpty() || name.length > 255) return false
        if (name == "." || name == "..") return false
        return name.none { it == '/' || it == '\\' || it == '\u0000' }
    }

    /**
     * [dir]/[name], or null unless the result really is a direct child of [dir] once both are
     * canonicalised. The belt to [isSafe]'s braces: even a name that passed the shape check can never
     * resolve outside the store (a symlink planted inside it included).
     */
    fun childOf(dir: File, name: String): File? {
        if (!isSafeFileName(name)) return null
        return runCatching {
            val root = dir.canonicalFile
            val f = File(dir, name)
            val canon = f.canonicalFile
            if (canon.parentFile == root) f else null
        }.getOrNull()
    }
}

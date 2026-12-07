package com.blaineam.haven.core

/**
 * Which URIs shared INTO Haven may be read (the ACTION_SEND / SEND_MULTIPLE share target).
 *
 * Haven reads a shared URI with its OWN permissions, so a URI that points back into Haven's private
 * storage would have Haven copy its own files (state, keys, decrypted caches) into a post or message.
 * Only a `content:` URI from someone else's provider is accepted; a `file:` URI, any other scheme, a
 * URI served by one of Haven's own providers, and anything that resolves into Haven's data directory
 * are dropped silently. The one exception is Haven's own outgoing-share staging dir
 * (`cache/shared-files/`, see res/xml/file_paths.xml), so sharing an attachment from Haven back into
 * Haven still works.
 *
 * Pure JVM, no Android types: MainActivity supplies the facts (scheme, authority, the canonical path the
 * opened descriptor resolves to) and this decides.
 */
object ShareUriPolicy {
    data class Facts(
        val scheme: String?,
        val authority: String?,
        /** True when [authority] is served by this app (its package owns the provider). */
        val ownAuthority: Boolean,
        /** Canonical path the opened descriptor resolves to, or null when it cannot be told (a pipe, a socket). */
        val resolvedPath: String?,
    )

    /**
     * @param privateRoots canonical paths of this app's private storage (dataDir and its aliases).
     * @param stagingDir canonical path of the outgoing-share staging dir (cache/shared-files).
     */
    fun mayRead(f: Facts, privateRoots: List<String>, stagingDir: String?): Boolean {
        if (!f.scheme.equals("content", ignoreCase = true)) return false
        if (f.authority.isNullOrBlank()) return false
        val path = f.resolvedPath
        val inStaging = path != null && stagingDir != null && isUnder(path, stagingDir)
        if (f.ownAuthority) return inStaging
        if (path != null && privateRoots.any { isUnder(path, it) } && !inStaging) return false
        return true
    }

    /** Is [path] [root] itself or inside it? Compares whole path segments, so `/a/bc` is not under `/a/b`. */
    fun isUnder(path: String, root: String): Boolean {
        val r = root.trimEnd('/')
        if (r.isEmpty()) return false
        return path == r || path.startsWith("$r/")
    }
}

package com.blaineam.haven.core

/**
 * Two rules for the banner an inbound message may raise, kept free of Android so they are unit-tested.
 *
 * Haven's Android push is a content-free doorbell: the banner is built here, after the message was
 * pulled from the relay and verified by the engine, never from push content. Both rules are still
 * enforced right before anything is shown (defence in depth):
 *
 *  * [NotifyAuthor]: the author must be a CURRENT member of the circle (or DM) and not blocked.
 *    Otherwise the banner is the generic "New activity" with no name, no text, no tap route.
 *  * [SeenWindow]: a bounded, persisted, per-sender window of notified message ids, so a re-delivered
 *    envelope (a relay replaying an old one, a re-sync) can never raise the same banner twice, and
 *    one sender cannot push another sender's ids out of the window.
 */
object NotifyAuthor {
    /** An author id shorter than this is too ambiguous to match a member by prefix. */
    const val MIN_PREFIX = 8

    /** [authorShort] is the feed's short author id (a prefix of the account id). */
    fun isMember(authorShort: String, memberHexes: Collection<String>): Boolean =
        authorShort.length >= MIN_PREFIX && memberHexes.any { it.startsWith(authorShort, ignoreCase = true) }

    fun isBlocked(authorShort: String, blockedHexes: Collection<String>): Boolean =
        authorShort.length >= MIN_PREFIX && blockedHexes.any { it.startsWith(authorShort, ignoreCase = true) }

    /** May this author be named (and their text shown) on a banner? Unknown membership is no. */
    fun mayName(authorShort: String, memberHexes: Collection<String>, blockedHexes: Collection<String>): Boolean =
        isMember(authorShort, memberHexes) && !isBlocked(authorShort, blockedHexes)
}

class SeenWindow(
    private val perSenderCap: Int = PER_SENDER_CAP,
    private val senderCap: Int = SENDER_CAP,
) {
    /** sender → ids, oldest first; the map's own order is least-recently-active sender first. */
    private val seen = LinkedHashMap<String, ArrayList<String>>()

    /** Record [id] for [sender]. False when it is already in that sender's window (a repeat). */
    @Synchronized fun admit(sender: String, id: String): Boolean {
        val key = sender.lowercase()
        val list = seen.remove(key) ?: ArrayList()
        seen[key] = list                       // re-insert: most recently active last
        if (list.contains(id)) return false
        list.add(id)
        while (list.size > perSenderCap) list.removeAt(0)
        while (seen.size > senderCap) seen.remove(seen.keys.first())
        return true
    }

    @Synchronized fun contains(sender: String, id: String): Boolean = seen[sender.lowercase()]?.contains(id) ?: false
    @Synchronized fun senderCount(): Int = seen.size
    @Synchronized fun countFor(sender: String): Int = seen[sender.lowercase()]?.size ?: 0

    /** One line per sender: `sender TAB id TAB id ...`. Ids never contain a tab or a line break. */
    @Synchronized fun encode(): String =
        seen.entries.joinToString("\n") { (s, ids) -> (listOf(s) + ids).joinToString("\t") }

    companion object {
        const val PER_SENDER_CAP = 128
        const val SENDER_CAP = 128
        /** Sender bucket for ids that predate per-sender tracking (the old flat set). */
        const val LEGACY_SENDER = "legacy"

        /** Rebuild from [encode] output; damaged lines are skipped, never fatal. */
        fun decode(text: String?, perSenderCap: Int = PER_SENDER_CAP, senderCap: Int = SENDER_CAP): SeenWindow {
            val w = SeenWindow(perSenderCap, senderCap)
            if (text.isNullOrEmpty()) return w
            for (line in text.split('\n')) {
                val parts = line.split('\t')
                if (parts.size < 2 || parts[0].isEmpty()) continue
                for (id in parts.drop(1)) if (id.isNotEmpty()) w.admit(parts[0], id)
            }
            return w
        }

        /** Carry the old flat id set into a window (kept: re-notifying an old message is exactly a replay). */
        fun fromLegacy(ids: Collection<String>, perSenderCap: Int = PER_SENDER_CAP, senderCap: Int = SENDER_CAP): SeenWindow {
            val w = SeenWindow(perSenderCap, senderCap)
            for (id in ids) if (id.isNotEmpty() && !id.contains('\t') && !id.contains('\n')) w.admit(LEGACY_SENDER, id)
            return w
        }
    }
}

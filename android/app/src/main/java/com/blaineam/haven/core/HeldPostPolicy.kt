package com.blaineam.haven.core

/** The hold/release decision. Pure, so it is tested on the JVM. */
object HeldPostPolicy {
    /** The videos a post shows (not its posters, originals or other companions). */
    fun videos(media: List<String>): List<String> =
        MediaVariants.displayRefs(media).filter { LocalMedia.isVideo(it) }

    /** May friends be sent a post now? Only once every video in it is somewhere they can fetch it.
     *  A circle with no relay has nothing to wait for. Apple `HeavyWorkPolicy.watchable` parity. */
    fun watchable(videos: List<String>, circleHasRelay: Boolean, onReadableRelay: (String) -> Boolean): Boolean =
        !circleHasRelay || videos.all(onReadableRelay)

    /**
     * Is [ref] on a relay someone else can read? [circleRelays] are the circle's relays, [ownIds] every
     * node id this device's in-process relay goes by, [holders] the relays confirmed to hold [ref].
     * Writing to my own relay is a local copy, so it counts only when it is the one the circle uses.
     * A circle with no relay of its own listed (a bucket-only circle) takes any relay that is not mine.
     */
    fun friendReadable(circleRelays: List<String>, ownIds: Set<String>, holders: Set<String>): Boolean {
        if (circleRelays.isNotEmpty() && circleRelays.all { it in ownIds }) return circleRelays.any { it in holders }
        val others = circleRelays.filterNot { it in ownIds }
        if (others.isNotEmpty()) return others.any { it in holders }
        return holders.any { it !in ownIds }
    }

    /**
     * Upload progress over a held post's videos: a landed video counts as 1, one with no measurement
     * as 0. Null (show an indeterminate bar) when there is nothing to measure.
     */
    fun uploadFraction(videos: List<String>, landed: (String) -> Boolean, measured: (String) -> Double?): Double? {
        if (videos.isEmpty()) return null
        var any = false
        var sum = 0.0
        for (ref in videos) {
            val f = if (landed(ref)) 1.0 else measured(ref)?.coerceIn(0.0, 1.0)
            if (f != null) { any = true; sum += f }
        }
        return if (any) sum / videos.size else null
    }
}

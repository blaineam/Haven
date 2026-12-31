package com.blaineam.haven.core

import java.security.MessageDigest

/**
 * Which 8 MB windows of a chunked media upload still have to cross the wire — and, just as
 * important, when skipping a window is SAFE.
 *
 * ---- Why resume at all -----------------------------------------------------------------------
 *
 * A large sealed video rides as 8 MB windows written IN ORDER to `haven/media/<ref>.p/<i>`, followed
 * by an `HVCHUNK1` manifest at `haven/media/<ref>`. The uploader used to re-send every window from 0
 * on each attempt, and on a phone leaving the app IS an interruption: a 600 MB video (≈75 windows)
 * would push maybe 20, get suspended, and start again at window 0 next time. It never converges —
 * the blob is simply larger than one uninterrupted session can push, and no amount of retrying fixes
 * that when every retry throws the progress away. That is the difference between "slow" and "never",
 * and it is why an upload could sit on the same indicator for hours. Chunk keys are content-addressed
 * and idempotent, so a window already stored never needs to cross the wire again.
 *
 * ---- Why the probe is a PREFIX scan ----------------------------------------------------------
 *
 * Windows are written strictly in order and the loop stops at the first failure, so a destination's
 * progress is always a PREFIX of the windows — never a hole in the middle. Probing sequentially and
 * stopping at the first miss therefore costs exactly (skipped + 1) probes: one probe when there is no
 * prior progress at all, which is what keeps this cheap on the common path. Probing every window
 * would cost a full download per window on the destinations that have no cheap existence check.
 *
 * ---- Why a probe is NOT enough: the silent-corruption trap -----------------------------------
 *
 * This is the correctness half, and it is not optional. Sealing is NOT byte-stable: the envelope
 * carries per-recipient key material (so its length moves as device rosters arrive) AND a fresh nonce
 * — so for an IDENTICAL recipient set the bytes differ while the length matches EXACTLY. iOS meets
 * this by re-sealing per upload attempt; here the at-rest file IS the seal, but it is still rewritten
 * for an existing ref: a ref is the digest of the PLAINTEXT, so re-storing the same photo re-seals it
 * under the same ref with a new nonce, and a local wipe + re-post or a repair of a stored blob that
 * won't decrypt does the same.
 *
 * Splice windows from one seal onto windows from another and the blob reassembles to precisely the
 * right length and decrypts to nothing. The equal-length case is the COMMON one, so it corrupts
 * SILENTLY, presents as "media won't open", and — the key being content-addressed and write-once — is
 * then frozen in place. One such blob is already in the field.
 *
 * The trap is that asking the destination "do you hold window i?" cannot tell "present" from "present
 * AND sliced from these bytes". Two ways to get a YES that must NOT be trusted:
 *
 *  * the seal was replaced PART-WAY through an upload. The destination now holds a mix: the leading
 *    windows this attempt rewrote, and a tail left over from the old seal. Every one of them probes
 *    present.
 *  * another device of the same account uploaded the same ref. Same plaintext, same ref, an entirely
 *    different seal — and own-device media sync makes this an ordinary occurrence, not a corner case.
 *
 * So a window is skipped only when WE wrote it, from THESE bytes: [trusted] caps the skip at the
 * high-water mark recorded for that destination under this exact fingerprint, and the probe then
 * confirms the bytes are still there (a relay may have swept them). Both must agree. The asymmetry is
 * the whole point — a cap that is too LOW costs a re-upload of bytes that were fine, while one that is
 * too high is permanent corruption. When in doubt, re-send.
 */
object MediaUploadPlan {

    /** 8 MB — well under the relay's 256 MB MAX_BLOB, and memory-safe on a low-heap phone. */
    const val CHUNK_BYTES = 8 * 1024 * 1024

    /**
     * Identity of the exact sealed bytes an upload is made of. Hashing a few hundred MB costs about a
     * second — trivial next to the tens of windows of network the resume decision is gating, and this
     * runs only when a reachable destination actually needs the blob.
     */
    fun sealFingerprint(blob: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(blob).joinToString("") { "%02x".format(it) }

    /**
     * What an earlier try left at a destination, as far as it may be ASKED about: the parts we ourselves wrote there from
     * these exact sealed bytes, and nothing beyond (see the two YES-you-must-not-trust cases above). [force] is the recovery
     * path, which came to OVERWRITE what is stored. No record, another seal or more bytes than there are: everything goes again.
     */
    fun trusted(force: Boolean, prior: PartRecord?, fp: String, size: Int): PartRecord? =
        prior?.takeIf { !force && fp.isNotEmpty() && it.fp == fp && it.sizes.sumOf { s -> s.toLong() } <= size }
}

/**
 * How large the next part of an upload is, by how fast the parts before it went.
 *
 * A relay takes a part only whole, and drops one that takes longer than half a minute plus a second for every 128 KB
 * (`body_deadline` in haven-net). An 8 MB part then needs 90 KB/s. On two bars of 5G no part was ever through in time,
 * each try began it again, and the video never got anywhere (Dec 30, 2026).
 *
 * Readers go by the manifest or simply join what is there: parts need not be alike. The same numbers as in
 * `MediaUploadPlan.swift` and `mediaresume.rs`.
 */
data class UploadParts(private val rate: Double? = null, private val atMost: Int = FIRST) {
    /** The next part. */
    val size: Int get() {
        val r = rate ?: return minOf(atMost, FIRST)
        var s = SMALLEST
        while (s < LARGEST && s * 2.0 <= r * AIM_SECONDS) s *= 2
        return minOf(s, atMost)
    }

    /** Whether a file goes as one: a photo needs no parts, unless the connection is known to be too slow for it. */
    fun asOne(bytes: Int): Boolean = bytes <= LARGEST && (rate == null || bytes / rate <= limit(bytes) / 2)

    /** A last scrap says more about the answer than about the speed. */
    fun landed(bytes: Int, seconds: Double): UploadParts =
        if (bytes < SMALLEST) this
        else UploadParts(bytes / maxOf(0.01, seconds), maxOf(atMost, minOf(LARGEST.toLong(), bytes * 4L).toInt()))

    /** Dropped or too slow, the next one is smaller either way. Cut off at once says nothing about the speed. */
    fun failed(bytes: Int, seconds: Double): UploadParts {
        val slower = if (seconds < 10) rate else minOf(rate ?: Double.MAX_VALUE, maxOf(1, bytes / 2) / seconds)
        return UploadParts(slower, maxOf(SMALLEST, minOf(atMost, bytes / 2)))
    }

    companion object {
        const val LARGEST = MediaUploadPlan.CHUNK_BYTES
        /** 8 KB/s is enough for one of these. Not below the 64 KB a file's key is looked for in. */
        const val SMALLEST = 256 * 1024
        /** With nothing known yet: quickly through where the connection is good, and in time where it is poor. */
        const val FIRST = 1024 * 1024
        private const val AIM_SECONDS = 15.0
        /** The longest a relay waits for all of a part. */
        fun limit(bytes: Int): Double = 30 + bytes / 131_072.0
    }
}

/**
 * How far an upload in parts got on one destination, and how each part was cut. [sending]: the one that was on its way
 * last. Its answer may be lost and the part there all the same, and another relay may have copied it by now: it must go
 * again exactly as it was cut.
 */
data class PartRecord(val fp: String, val sizes: List<Int> = emptyList(), val sending: Int? = null) {
    val done: Int get() = sizes.sum()

    /** `<fp>:<parts>;1048576*1,8388608*70;<sending>`. An older version can't read it, and sends everything again. */
    fun encode(): String {
        val runs = ArrayList<Pair<Int, Int>>()
        for (s in sizes) {
            val last = runs.lastOrNull()
            if (last?.first == s) runs[runs.size - 1] = s to last.second + 1 else runs.add(s to 1)
        }
        return "$fp:${sizes.size};${runs.joinToString(",") { "${it.first}*${it.second}" }};${sending ?: 0}"
    }

    companion object {
        /** What [encode] wrote, or an older `<fp>:<windows>` with windows of 8 MB. Anything else is dropped, not guessed at. */
        fun decode(v: String): PartRecord? {
            val f = v.split(';')
            val colon = f[0].lastIndexOf(':')
            if (colon <= 0) return null
            val fp = f[0].substring(0, colon)
            val n = f[0].substring(colon + 1).toIntOrNull()?.takeIf { it in 0..100_000 } ?: return null
            if (f.size == 1) return PartRecord(fp, List(n) { MediaUploadPlan.CHUNK_BYTES })
            if (f.size != 3) return null
            val sizes = ArrayList<Int>()
            for (run in f[1].split(',').filter { it.isNotEmpty() }) {
                val p = run.split('*').map { it.toIntOrNull() ?: return null }
                if (p.size != 2 || p[0] <= 0 || p[1] <= 0 || sizes.size + p[1].toLong() > n) return null
                repeat(p[1]) { sizes.add(p[0]) }
            }
            val sending = f[2].toIntOrNull() ?: return null
            return if (sizes.size == n) PartRecord(fp, sizes, sending.takeIf { it > 0 }) else null
        }
    }
}

/** One upload in parts, without any network of its own. */
object MediaPartsUpload {
    /** Pauses before a part is sent again. */
    private val RETRY_GAPS_MS = longArrayOf(400, 1_500)

    /**
     * Send [size] bytes in parts, going on where an earlier try ([prior]) stopped, and answer how it was cut: the manifest is
     * the caller's, and last. [exists] says whether part i is there (null: no answer to that), [put] sends the bytes from..to
     * as part i, [connection] whether an error is the way there and not the relay's word, [record] keeps what is known after
     * each step. [seen] leading parts were put there minutes ago: no need to ask for each of a hundred at every try.
     * [force]: nothing that is there may be trusted, it is what this upload came to replace. [layout]: how the copy that is there
     * was cut, when it is one of a file this long. Its other parts may still be there, or with another relay that copied them:
     * parts cut in another way would not join with those.
     */
    suspend fun send(
        size: Int, fp: String, force: Boolean, prior: PartRecord?, seen: Int = 0, layout: List<Int> = emptyList(),
        speed: () -> UploadParts, learned: (UploadParts) -> Unit,
        exists: suspend (Int) -> Boolean?, put: suspend (Int, Int, Int) -> Result<Unit>, connection: (Throwable) -> Boolean,
        record: (PartRecord) -> Unit, now: () -> Double, nap: suspend (Long) -> Unit,
    ): Result<List<Int>> {
        val known = MediaUploadPlan.trusted(force, prior, fp, size)
        val before = known?.sizes ?: emptyList()
        var skip = 0
        while (skip < before.size && (skip < seen || exists(skip) == true)) skip++
        // Part `skip` as it was cut before, while it may be there: see [PartRecord].
        var held = before.getOrNull(skip) ?: known?.sending
        val sizes = ArrayList(before.take(skip))
        var at = sizes.sum()
        var there = layout
        record(PartRecord(fp, sizes.toList()))
        while (at < size) {
            val i = sizes.size
            if (held != null && exists(i) == false) held = null
            var tries = 0
            while (true) {
                val asThere = there.getOrNull(i)?.takeIf { there.subList(0, i) == sizes }
                val length = minOf(held ?: asThere ?: speed().size, size - at)
                record(PartRecord(fp, sizes.toList(), length))
                val asked = now()
                val r = put(i, at, at + length)
                if (r.isSuccess) {
                    learned(speed().landed(length, now() - asked))
                    sizes.add(length); at += length
                    break
                }
                val e = r.exceptionOrNull()!!
                if (!connection(e)) return Result.failure(e)
                learned(speed().failed(length, now() - asked))
                if (tries == RETRY_GAPS_MS.size) return Result.failure(e)
                nap(RETRY_GAPS_MS[tries++])
                held = if (exists(i) == false) null else length
                there = emptyList()   // cut like that it may never get there
            }
            held = null
            // After the part is on the far side, never before.
            record(PartRecord(fp, sizes.toList()))
        }
        return Result.success(sizes)
    }
}

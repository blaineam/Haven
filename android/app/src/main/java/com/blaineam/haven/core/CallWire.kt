package com.blaineam.haven.core

/**
 * Byte-exact Kotlin port of the iOS CallManager signaling frames (apple/HavenApp/CallManager.swift).
 * Mesh group calls: a session id + roster; every participant opens one WebRTC connection to every
 * other (no SFU); the lexicographically smaller hex is the offerer (glare-free).
 *
 * All call frames lead with the sender's 64-char node-id hex, so HavenNet can drop blocked senders.
 *
 *   21 group-invite : [hex64][lp sessionId][lp groupName][lp rosterCSV][lp sentAtSecs?]
 *   11 accept       : [hex64][lp sessionId]
 *   12 hangup       : [hex64]
 *   16/17/18 signal : [hex64][lp sessionId][json]      (offer / answer / ice; SDP or candidate JSON)
 *   10 legacy invite: [hex64][name utf8]
 *   30 handled-elsewhere: [hex64][lp sessionId]
 */
object CallWire {
    const val INVITE = 10
    const val ACCEPT = 11
    const val HANGUP = 12
    const val OFFER = 16
    const val ANSWER = 17
    const val ICE = 18
    const val GROUP_INVITE = 21
    const val CAMERA = 22   // [hex64][lp sessionId][on byte] — peer camera on/off (avoid frozen frame)
    /** [hex64][lp sessionId] — "I answered/declined this call on another of MY devices, stand down".
     *  Sent only to one's OWN devices, and only ever silences a device still RINGING (see
     *  CallManager.handleHandledElsewhere). Rides the sealed+signed call path: it can silence a
     *  ringing phone, so it must be no more forgeable than an invite. */
    const val HANDLED_ELSEWHERE = 30
    /** My account ENDED this session on another device: tear down even if already answered here.
     *  HANDLED_ELSEWHERE (30) deliberately only silences a device still RINGING, so an established
     *  call ended elsewhere left this one in a dead call. iOS frame 35 parity. */
    const val ENDED_ELSEWHERE = 35

    private fun hexHead(payload: ByteArray): String? {
        if (payload.size < 64) return null
        val from = String(payload.copyOfRange(0, 64), Charsets.UTF_8)
        return if (from.length == 64) from else null
    }

    // ---- builders ----

    /** The 4th LP field is the send time (unix seconds, decimal) so receivers can refuse to ring
     *  for a stale relay-replayed copy; every platform's parser tolerates trailing fields, so
     *  older receivers are unaffected. */
    fun groupInvite(
        myHex: String,
        sessionId: String,
        groupName: String,
        rosterCsv: String,
        sentAtSecs: Long = System.currentTimeMillis() / 1000,
    ): ByteArray {
        val out = ArrayList<Byte>()
        myHex.toByteArray(Charsets.UTF_8).forEach { out.add(it) }
        Wire.lpAppend(out, sessionId.toByteArray(Charsets.UTF_8))
        Wire.lpAppend(out, groupName.toByteArray(Charsets.UTF_8))
        Wire.lpAppend(out, rosterCsv.toByteArray(Charsets.UTF_8))
        Wire.lpAppend(out, sentAtSecs.toString().toByteArray(Charsets.UTF_8))
        return out.toByteArray()
    }

    fun accept(myHex: String, sessionId: String): ByteArray {
        val out = ArrayList<Byte>()
        myHex.toByteArray(Charsets.UTF_8).forEach { out.add(it) }
        Wire.lpAppend(out, sessionId.toByteArray(Charsets.UTF_8))
        return out.toByteArray()
    }

    /** Frame 12 — NAMES ITS SESSION, same shape as [accept].
     *
     *  It used to be the bare sender hex, which made a hangup impossible to attribute: hangups are
     *  retransmitted and the relay can deliver one late, so a BYE from a call that ended minutes ago
     *  still arrives and the receiver had no way to tell it apart from a live one. It would end
     *  whatever call was running. Appending the session is backward compatible — a reader that only
     *  takes the leading 64 bytes is unaffected. */
    fun hangup(myHex: String, sessionId: String): ByteArray = accept(myHex, sessionId)

    /** Frame 30 — same shape as [accept], so the receiver reads the session it names. */
    fun handledElsewhere(myHex: String, sessionId: String): ByteArray = accept(myHex, sessionId)

    /** Frame 22: tell peers my camera is on/off so they show my avatar instead of a frozen last frame. */
    /**
     * `[hex64][lp sessionId][u64 LE stamp][flag]`. The stamp says WHEN the state was set: a call
     * frame travels by more than one lane (sent directly, and left on the relay for the in-call
     * poll), so "on" can arrive after the "off" that followed it, and the receiver drops the stale
     * one ([cameraStamp]). A reader that predates the stamp takes the leading id and the last byte,
     * as it always did.
     */
    fun cameraState(myHex: String, sessionId: String, on: Boolean, stamp: Long = System.currentTimeMillis()): ByteArray {
        val out = ArrayList<Byte>()
        myHex.toByteArray(Charsets.UTF_8).forEach { out.add(it) }
        Wire.lpAppend(out, sessionId.toByteArray(Charsets.UTF_8))
        for (i in 0 until 8) out.add(((stamp ushr (8 * i)) and 0xff).toByte())
        out.add(if (on) 1 else 0)
        return out.toByteArray()
    }

    /** The stamp of a camera-state frame, or null for the older layout (applied as it arrives). */
    fun cameraStamp(payload: ByteArray): Long? {
        if (payload.size < 66) return null
        val n = (payload[64].toInt() and 0xff) or ((payload[65].toInt() and 0xff) shl 8)
        if (payload.size != 66 + n + 9) return null
        var v = 0L
        for (i in 0 until 8) v = v or ((payload[66 + n + i].toLong() and 0xff) shl (8 * i))
        return v
    }

    /** (from, cameraOn). iOS reads only the leading hex + trailing flag byte, so we match that. */
    fun parseCameraState(payload: ByteArray): Pair<String, Boolean>? {
        val from = hexHead(payload) ?: return null
        val on = payload.isNotEmpty() && payload.last() == 1.toByte()
        return from to on
    }

    /** offer/answer/ice body: [hex64][lp sessionId][json]. */
    fun signal(myHex: String, sessionId: String, json: ByteArray): ByteArray {
        val out = ArrayList<Byte>()
        myHex.toByteArray(Charsets.UTF_8).forEach { out.add(it) }
        Wire.lpAppend(out, sessionId.toByteArray(Charsets.UTF_8))
        json.forEach { out.add(it) }
        return out.toByteArray()
    }

    // ---- parsers ----

    /** [sentAt] is null when the sender predates the timestamp field. */
    data class GroupInvite(val from: String, val sessionId: String, val groupName: String, val roster: List<String>, val sentAt: Long? = null)

    fun parseGroupInvite(payload: ByteArray): GroupInvite? {
        val from = hexHead(payload) ?: return null
        val r = Wire.Reader(payload, 64)
        val sid = r.lp()?.let { String(it, Charsets.UTF_8) } ?: return null
        val gname = r.lp()?.let { String(it, Charsets.UTF_8) } ?: return null
        val rosterStr = r.lp()?.let { String(it, Charsets.UTF_8) } ?: return null
        if (sid.isEmpty()) return null
        val roster = rosterStr.split(",").map { it.trim() }.filter { it.length == 64 }
        val sentAt = r.lp()?.let { String(it, Charsets.UTF_8).toLongOrNull() }
        return GroupInvite(from, sid, gname.ifEmpty { "Group call" }, roster, sentAt)
    }

    data class Accept(val from: String, val sessionId: String)

    fun parseAccept(payload: ByteArray): Accept? {
        val from = hexHead(payload) ?: return null
        val r = Wire.Reader(payload, 64)
        val sid = r.lp()?.let { String(it, Charsets.UTF_8) } ?: ""
        return Accept(from, sid)
    }

    fun parseHangup(payload: ByteArray): String? = hexHead(payload)

    /**
     * Does a received BYE (frame 12) apply to the session this device is in?
     *
     * Frame 12 is ACCEPT-SHAPED — `[hex64][lp sessionId]` — and has to be read that way. It was read
     * with [parseSignal] instead, and a hangup body carries no JSON after the session id, so
     * parseSignal always took its legacy branch and handed back the caller-supplied FALLBACK — the
     * receiver's own live session. The gate then compared our session with itself and let every
     * frame through, which is the same as having no gate at all.
     *
     * That is not theoretical: hangups are retransmitted and the relay replays them, so the BYE of
     * the call that just ended lands a second or two into the NEXT one. Measured on the QA fleet
     * (2026-09-02): an incoming call rang for 0.9s, the previous call's replayed BYE tore it down,
     * and the session was tombstoned — so all 30-odd invite retransmits that followed were dropped
     * and the phone never rang again for that call. iOS handleHangup / desktop parse_hangup parity.
     *
     * Senders that predate the session id send a bare hex; those still apply, so this only ever
     * tightens behaviour.
     */
    fun hangupAppliesTo(payload: ByteArray, mySession: String): Boolean {
        val sid = parseAccept(payload)?.sessionId ?: return false
        if (sid.isEmpty()) return true                       // legacy sender: nothing to match on
        return mySession.isNotEmpty() && sid == mySession
    }

    fun parseInviteName(payload: ByteArray): Pair<String, String>? {
        val from = hexHead(payload) ?: return null
        val name = if (payload.size > 64) String(payload.copyOfRange(64, payload.size), Charsets.UTF_8) else "Someone"
        return from to name
    }

    data class Signal(val from: String, val sessionId: String, val json: ByteArray)

    /**
     * Decode `[hex64][lp sessionId?][json]`. The session id is optional (legacy 1:1 frames omit it).
     * JSON always starts with '{', which disambiguates the legacy framing — matching iOS parseSignal.
     */
    fun parseSignal(payload: ByteArray, fallbackSession: String): Signal? {
        val from = hexHead(payload) ?: return null
        val body = payload.copyOfRange(64, payload.size)
        if (body.isEmpty()) return null
        val r = Wire.Reader(body, 0)
        val sidBytes = r.lp()
        if (sidBytes != null) {
            val sid = String(sidBytes, Charsets.UTF_8)
            if (sid.isNotEmpty() && r.off < body.size && body[r.off] == '{'.code.toByte()) {
                return Signal(from, sid, body.copyOfRange(r.off, body.size))
            }
        }
        // Legacy: body is raw JSON; infer the session.
        return Signal(from, fallbackSession, body)
    }
}

/**
 * SDP / ICE JSON, byte-compatible with the iOS CallSignal enum so an Android phone and an iPhone
 * can negotiate a call:
 *   SDP       : { "t": "offer"|"answer", "sdp": "<sdp>" }
 *   candidate : { "c": "<candidate>", "m": <sdpMLineIndex>, "i": "<sdpMid>"? }
 */
object CallSignal {
    /** [hairpinHalf] is this side's 32 random bytes for sealing relayed call media (see [HairpinSeal]);
     *  it rides only inside the sealed, signed signalling frame, as base64 under `hk`. */
    fun encodeSdp(type: String, sdp: String, hairpinHalf: ByteArray? = null): ByteArray {
        val o = org.json.JSONObject().put("t", type).put("sdp", sdp)
        if (hairpinHalf != null) o.put("hk", android.util.Base64.encodeToString(hairpinHalf, android.util.Base64.NO_WRAP))
        return o.toString().toByteArray(Charsets.UTF_8)
    }

    /** The peer's hairpin key half from an offer or answer, if it sent a well-formed one. */
    fun hairpinHalf(json: ByteArray): ByteArray? = runCatching {
        val b64 = org.json.JSONObject(String(json, Charsets.UTF_8)).getString("hk")
        HairpinSeal.validHalf(java.util.Base64.getDecoder().decode(b64))
    }.getOrNull()

    data class Sdp(val type: String, val sdp: String)

    fun decodeSdp(json: ByteArray): Sdp? = runCatching {
        val o = org.json.JSONObject(String(json, Charsets.UTF_8))
        Sdp(o.getString("t"), o.getString("sdp"))
    }.getOrNull()

    fun encodeCandidate(candidate: String, mLineIndex: Int, mid: String?): ByteArray {
        val o = org.json.JSONObject().put("c", candidate).put("m", mLineIndex)
        if (mid != null) o.put("i", mid)
        return o.toString().toByteArray(Charsets.UTF_8)
    }

    data class Candidate(val candidate: String, val mLineIndex: Int, val mid: String?)

    fun decodeCandidate(json: ByteArray): Candidate? = runCatching {
        val o = org.json.JSONObject(String(json, Charsets.UTF_8))
        Candidate(o.getString("c"), o.getInt("m"), if (o.has("i")) o.getString("i") else null)
    }.getOrNull()
}


/**
 * Offers and answers already applied, by the exact sealed bytes that carried them.
 *
 * A call frame travels by more than one route (direct, relay forward, the relay's live lane under
 * each circle) and the relay copies can land many seconds late. A late copy of an OLD offer was
 * applied again: a screen share that had ended came back and went away again on the other side, and
 * the next real offer then failed to carry its picture (e2e `screenshare … [again]`). Sealing is
 * randomised, so identical bytes are always the same transmission. Rust `SdpReplay`, Apple
 * `SdpReplay` parity.
 */
class SdpReplay(private val keep: Int = 512) {
    private val seen = LinkedHashSet<String>()

    /** True the first time these bytes are offered (and for every frame that is not an offer or an
     *  answer); false for a copy already applied. */
    @Synchronized
    fun firstTime(type: Int, sealed: ByteArray): Boolean {
        if (type != Wire.SDP_OFFER && type != Wire.SDP_ANSWER) return true
        val md = java.security.MessageDigest.getInstance("SHA-256")
        md.update(type.toByte()); md.update(sealed)
        val key = md.digest().joinToString("") { "%02x".format(it) }
        if (!seen.add(key)) return false
        if (seen.size > keep) seen.iterator().let { it.next(); it.remove() }
        return true
    }
}

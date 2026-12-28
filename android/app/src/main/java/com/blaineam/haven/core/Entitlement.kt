package com.blaineam.haven.core

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/**
 * Haven Plus (optional paid tier) — docs/PAID-TIER.md, machine-readable table docs/paid-tier.json.
 *
 * HARD RULES: entitlement is read ONLY by the composer / picker / theme-chooser UI. It never appears in
 * a frame, relay request, push, signed profile, backup or sync, and receive / decode / display code never
 * reads it. The cache is app-private preferences (`plus_entitlement`), excluded from every backup.
 */
enum class Tier { FREE, PLUS }

/** The pure spec table and gate rules. No Android, no state: unit-tested against docs/paid-tier.json. */
object PlusPolicy {
    const val FREE_VIDEO_SECONDS = 180
    const val PAID_VIDEO_SECONDS = 900
    const val FREE_VOICE_SECONDS = 180
    const val PAID_VOICE_SECONDS = 900

    val freeEmojiGroups: Set<String> = setOf("Smileys & Emotion", "People & Body")
    val freePalettes: Set<String> = setOf("sunset", "neutral")
    val paidPalettes: List<String> = listOf("ocean", "forest", "rose", "ember", "sky", "grape")

    fun videoLimitSeconds(tier: Tier): Int = if (tier == Tier.PLUS) PAID_VIDEO_SECONDS else FREE_VIDEO_SECONDS
    fun voiceLimitSeconds(tier: Tier): Int = if (tier == Tier.PLUS) PAID_VOICE_SECONDS else FREE_VOICE_SECONDS

    fun isEmojiGroupFree(group: String): Boolean = group in freeEmojiGroups
    fun canUseEmojiGroup(group: String, tier: Tier): Boolean = tier == Tier.PLUS || isEmojiGroupFree(group)

    fun isPaletteFree(id: String): Boolean = id in freePalettes
    fun canUsePalette(id: String, tier: Tier): Boolean = tier == Tier.PLUS || isPaletteFree(id)

    /** The palette the CHOOSER shows as selected: a saved paid palette without entitlement shows sunset.
     *  Display of existing posts is never affected (they use the author's stored palette / the theme). */
    fun chooserPaletteId(saved: String, tier: Tier): String =
        if (canUsePalette(saved, tier)) saved else "sunset"

    /** A free sender asked for [seconds] of video: refused only above the tier limit. */
    fun videoAllowed(seconds: Double, tier: Tier): Boolean = seconds <= videoLimitSeconds(tier)
    fun voiceAllowed(seconds: Int, tier: Tier): Boolean = seconds <= voiceLimitSeconds(tier)

    // Owner decisions 2026-12-13, and 2026-12-27: the limits hold on EVERY Android build, because no paid feature is
    // given away on one store. The Play build has no unlock path and never names one (src/play).
    const val FREE_MEDIA_PER_POST = 10
    const val PAID_MEDIA_PER_POST = 30
    const val FREE_CALL_PARTICIPANTS = 3
    const val HQ_STILL_LONG_EDGE = 3072
    const val HQ_STILL_JPEG_QUALITY = 85

    private fun open(tier: Tier) = tier == Tier.PLUS
    fun mediaPerPostLimit(tier: Tier): Int = if (open(tier)) PAID_MEDIA_PER_POST else FREE_MEDIA_PER_POST
    /** Slots left for ADDING media. A draft already over the limit gets 0 but is never blocked from sending. */
    fun mediaSlotsLeft(current: Int, pending: Int, tier: Tier): Int =
        maxOf(0, mediaPerPostLimit(tier) - current - pending)
    fun customEmojiAllowed(tier: Tier, usedBefore: Boolean): Boolean = open(tier) || usedBefore
    fun gifAllowed(tier: Tier, usedBefore: Boolean): Boolean = open(tier) || usedBefore
    fun highQualityAllowed(tier: Tier): Boolean = open(tier)
    fun sendOriginalAllowed(tier: Tier): Boolean = open(tier)
    /** Local only: nothing about anyone's tier is an input or is sent. */
    fun callSizeAllowed(participants: Int, tier: Tier): Boolean = open(tier) || participants <= FREE_CALL_PARTICIPANTS

    /** Plus only with a verified licence (direct build). There is no grandfathering on Android: Haven was never sold there. */
    fun tier(licensed: Boolean): Tier = if (licensed) Tier.PLUS else Tier.FREE
}

/** Device-local entitlement state (composer/picker/theme-chooser read this; nothing else may). */
object Entitlement {
    private var hasLicence by mutableStateOf(false)

    /** Current tier; Compose-observable. */
    val tier: Tier get() = PlusPolicy.tier(hasLicence)
    val isPlus: Boolean get() = tier == Tier.PLUS

    /** Direct distribution: a verified licence is (or is no longer) held. In memory only: DirectUnlock.init re-derives it
     *  from the stored licence on every start, so nothing here can be forged by editing preferences. The Play build never calls this. */
    fun setLicensed(value: Boolean) { hasLicence = value }

    /** The direct build shows what is locked and how to unlock it. The Play build leaves a locked thing out altogether. */
    val showsLocked: Boolean get() = DirectUnlock.AVAILABLE

    private var usedEmoji by mutableStateOf(false)
    private var usedGifs by mutableStateOf(false)

    private var appContext: Context? = null
    private var loaded = false
    private var probe: (() -> Triple<Boolean, Boolean, Boolean>)? = null
    /** Registered at app start. The probe reads LOCAL stores only (own custom emoji, saved GIFs, Klipy consent). */
    fun attachUsedBeforeProbe(context: Context, p: () -> Triple<Boolean, Boolean, Boolean>) {
        appContext = context.applicationContext; probe = p
    }
    private fun ensureDecided() {
        val c = appContext ?: return
        if (loaded) return
        loaded = true
        val (e, g, k) = runCatching { probe?.invoke() }.getOrNull() ?: return
        decideUsedBefore(c, e, g, k)
    }

    /** Once, from LOCAL data only: did this install already author custom emoji, keep GIFs or opt in to Klipy? */
    fun decideUsedBefore(context: Context, hasOwnEmoji: Boolean, hasGifs: Boolean, klipyOn: Boolean) {
        val p = context.getSharedPreferences("plus_used_before", Context.MODE_PRIVATE)
        if (!p.contains("decided")) {
            p.edit().putBoolean("emoji", hasOwnEmoji).putBoolean("gif", hasGifs || klipyOn).putBoolean("decided", true).apply()
        }
        usedEmoji = p.getBoolean("emoji", false); usedGifs = p.getBoolean("gif", false)
    }

    fun canSendCustomEmoji(): Boolean { ensureDecided(); return PlusPolicy.customEmojiAllowed(tier, usedEmoji) }
    fun canSendGif(): Boolean { ensureDecided(); return PlusPolicy.gifAllowed(tier, usedGifs) }
    fun canUseHighQuality() = PlusPolicy.highQualityAllowed(tier)
    fun canSendOriginal() = PlusPolicy.sendOriginalAllowed(tier)
    fun mediaSlotsLeft(current: Int, pending: Int) = PlusPolicy.mediaSlotsLeft(current, pending, tier)
    fun callSizeAllowed(participants: Int) = PlusPolicy.callSizeAllowed(participants, tier)

    /** Whether to show the custom-emoji and GIF controls at all: always where the lock can be explained, else only when they work. */
    val offersCustomEmoji: Boolean get() = showsLocked || canSendCustomEmoji()
    val offersGifs: Boolean get() = showsLocked || canSendGif()
    val offersGifSearch: Boolean get() = KlipyGifs.searchAvailable && offersGifs
}

/** What a person ran into. `LimitSheet` (src/play and src/direct, package ui) says something about it in that build's own words. */
enum class Limit { EMOJI, CUSTOM_EMOJI, GIF, POST_MEDIA, PHOTO_QUALITY, SEND_ORIGINAL, PALETTE, VOICE_LENGTH, CALL_SIZE }

/** Main-thread toast for a refused send-side clip (the refusal channel itself stays `null`). */
object LimitToast {
    fun videoTooLong(context: Context, seconds: Int) {
        val app = context.applicationContext
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            android.widget.Toast.makeText(app, com.blaineam.haven.ui.videoTooLongText(app, seconds), android.widget.Toast.LENGTH_LONG).show()
        }
    }
}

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
    const val PRODUCT_MONTHLY = "haven.plus.monthly"
    const val PRODUCT_YEARLY = "haven.plus.yearly"
    const val PRODUCT_LIFETIME = "haven.plus.lifetime"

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

    /**
     * One-time grandfather decision on the first run of the paid-tier release.
     * [decided] is the stored marker (null = never decided). An install that already held Haven state
     * (any `haven.*` preferences file other than `haven.install.xml`) predates the paid tier.
     */
    fun grandfatherDecision(decided: Boolean?, prefsFileNames: List<String>): Boolean =
        decided ?: prefsFileNames.any { it.startsWith("haven.") && it != "haven.install.xml" }

    fun tier(purchased: Boolean, grandfathered: Boolean): Tier =
        if (purchased || grandfathered) Tier.PLUS else Tier.FREE
}

/** Device-local entitlement state (composer/picker/theme-chooser read this; nothing else may). */
object Entitlement {
    private const val PREFS = "plus_entitlement"   // not `haven.*`: must not look like prior Haven state
    private const val KEY_PURCHASED = "purchased"
    private const val KEY_GRANDFATHERED = "grandfathered"

    private var prefs: android.content.SharedPreferences? = null

    private var hasPurchase by mutableStateOf(false)
    private var grandfathered by mutableStateOf(false)

    /** Current tier; Compose-observable. */
    val tier: Tier get() = PlusPolicy.tier(hasPurchase, grandfathered)
    val isPlus: Boolean get() = tier == Tier.PLUS
    val isGrandfathered: Boolean get() = grandfathered

    /** Call from Application.onCreate right after InstallRecord.ensure, before other stores write state. */
    fun init(context: Context) {
        val app = context.applicationContext
        val p = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs = p
        val decided = if (p.contains(KEY_GRANDFATHERED)) p.getBoolean(KEY_GRANDFATHERED, false) else null
        val names = java.io.File(app.applicationInfo.dataDir, "shared_prefs").list()?.toList().orEmpty()
        val g = PlusPolicy.grandfatherDecision(decided, names)
        if (decided == null) p.edit().putBoolean(KEY_GRANDFATHERED, g).commit()
        grandfathered = g
        hasPurchase = p.getBoolean(KEY_PURCHASED, false)
    }

    /** Result of a Play query / purchase update. Cached locally only. */
    fun setPurchased(value: Boolean) {
        hasPurchase = value
        prefs?.edit()?.putBoolean(KEY_PURCHASED, value)?.apply()
    }
}

/** Main-thread toast for a refused send-side clip (the refusal channel itself stays `null`). */
object PlusToast {
    fun videoLimit(context: Context, seconds: Int) {
        val app = context.applicationContext
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            android.widget.Toast.makeText(app,
                app.getString(com.blaineam.haven.R.string.plus_video_limit, seconds / 60),
                android.widget.Toast.LENGTH_LONG).show()
        }
    }
}

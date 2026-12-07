package com.blaineam.haven.core

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.PersistableBundle

/**
 * Copy a Haven link to the clipboard marked SENSITIVE, so Android 13+ hides its preview in the
 * clipboard overlay and keyboards' clipboard strips. Invite, post and relay links carry the keys
 * that open them in their #fragment, so they are treated like a password, not like ordinary text.
 */
object SensitiveClip {
    /** `ClipDescription.EXTRA_IS_SENSITIVE` (API 33); the literal works on older releases too, which ignore it. */
    const val EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE"

    fun copy(context: Context, label: String, text: String) {
        val clip = ClipData.newPlainText(label, text)
        clip.description.extras = PersistableBundle().apply { putBoolean(EXTRA_IS_SENSITIVE, true) }
        (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(clip)
    }
}

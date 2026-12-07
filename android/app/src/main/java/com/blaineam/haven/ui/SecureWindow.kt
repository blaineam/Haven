package com.blaineam.haven.ui

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.view.WindowManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.LocalContext

/**
 * FLAG_SECURE on the activity window, shared by everything that needs it.
 *
 * FLAG_SECURE keeps a window out of screenshots, screen recordings and the Recents thumbnail. Several
 * screens want it for their own reasons (a revealed secret message, a locked circle's feed, a locked
 * Messages tab), and a plain add/clear from each would let one screen clear the flag another still
 * needs. Each holder names a reason; the flag is on while any reason is held.
 */
object SecureWindow {
    private val reasons = HashSet<String>()

    /** Pure decision, for tests: the flag is wanted while any reason is held. */
    @Synchronized fun wanted(): Boolean = reasons.isNotEmpty()

    @Synchronized fun set(activity: Activity?, reason: String, on: Boolean) {
        if (on) reasons.add(reason) else reasons.remove(reason)
        val w = activity?.window ?: return
        if (reasons.isNotEmpty()) w.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        else w.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }

    @Synchronized internal fun clearForTest() { reasons.clear() }
}

internal fun Context.findHostActivity(): Activity? {
    var c: Context? = this
    while (c is ContextWrapper) { if (c is Activity) return c; c = c.baseContext }
    return null
}

/** Hold FLAG_SECURE under [reason] while [on] is true and this composable is on screen. */
@Composable
fun SecureWhile(on: Boolean, reason: String) {
    val activity = LocalContext.current.findHostActivity()
    DisposableEffect(on, reason, activity) {
        SecureWindow.set(activity, reason, on)
        onDispose { SecureWindow.set(activity, reason, false) }
    }
}

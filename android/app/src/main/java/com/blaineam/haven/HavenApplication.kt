package com.blaineam.haven

import android.app.Application
import com.blaineam.haven.core.Notifications
import com.blaineam.haven.core.SyncWorker

/** App entry. FFI/identity init is lazy via HavenCore.get(); here we wire background sync. */
class HavenApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        // An erase the user confirmed and the process died in the middle of: finish it BEFORE anything below
        // (or any later HavenCore access) can read half-erased state. A failure is left for the launch gate.
        runCatching { com.blaineam.haven.core.IdentityGate.resumePending(this) }
        com.blaineam.haven.core.QaStats.mark("app_create")   // DEBUG launch timeline
        Notifications.ensureChannel(this)
        com.blaineam.haven.core.CircleLock.init(this)   // cheap; avoids an uninit access during first compose
        com.blaineam.haven.core.AvatarStore.init(this)  // photo avatars for feed/people/story-tray
        com.blaineam.haven.core.ScheduledStore.init(this)  // load + fire any due scheduled posts
        com.blaineam.haven.core.CircleSettings.init(this)  // per-circle save/optimize/retention overrides
        com.blaineam.haven.core.HiddenStore.init(this)     // posts the user hid from their own feed
        com.blaineam.haven.core.RelayNudge.init(this)      // per-circle "relay nudge dismissed" flags
        com.blaineam.haven.core.AppearancePrefs.init(this)  // per-device palette (appearance.palette) before first compose
        com.blaineam.haven.core.MultiCircleHint.init(this)  // one-time "press and hold Post" tip state
        com.blaineam.haven.core.LowDataMonitor.init(this)  // classify the link before anything sends
        com.blaineam.haven.support.RatingManager.recordLaunch(this)  // rating gates: one cold start
        SyncWorker.schedule(this)
        com.blaineam.haven.core.QaStats.mark("app_created")
    }
}

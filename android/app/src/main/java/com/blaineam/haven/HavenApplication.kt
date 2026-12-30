package com.blaineam.haven

import android.app.Application
import com.blaineam.haven.core.Notifications
import com.blaineam.haven.core.SyncWorker

/** App entry. FFI/identity init is lazy via HavenCore.get(); here we wire background sync. */
class HavenApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        // An erase the user confirmed and the previous process left unfinished: finish it (off this thread) and
        // relaunch. Until then NOTHING else initialises — the stores below would recreate files mid-wipe.
        if (com.blaineam.haven.core.IdentityGate.beginResumeIfPending(this)) return
        // Record the install date BEFORE anything writes Haven state, so a new install is stamped with the
        // day it first ran (the dated default of the hosted relay's older request signature).
        runCatching { com.blaineam.haven.core.InstallRecord.ensure(this) }
        runCatching { com.blaineam.haven.core.DirectUnlock.init(this) }
        runCatching { com.blaineam.haven.core.Entitlement.attachUsedBeforeProbe(this) {
            val me = setOf(runCatching { com.blaineam.haven.core.HavenNet.accountNodeHex }.getOrDefault(""),
                runCatching { com.blaineam.haven.core.HavenNet.nodeIdHex }.getOrDefault("")).filter { it.isNotEmpty() }.map { it.lowercase() }.toSet()
            val own = com.blaineam.haven.core.CircleEmojiStore.entries(com.blaineam.haven.core.HavenNet.activeCircle.value).any { it.author.lowercase() in me }
            Triple(own, com.blaineam.haven.core.MyGifs.list().isNotEmpty(), com.blaineam.haven.core.KlipyGifs.isOn)
        } }
        runCatching { com.blaineam.haven.core.KlipyGifs.init(this) }   // device-local Klipy consent (backup-excluded prefs)
        com.blaineam.haven.core.QaStats.mark("app_create")   // DEBUG launch timeline
        com.blaineam.haven.core.AnswerToken.init(this)  // per-install, so an earlier process's Answer tap still works
        Notifications.ensureChannel(this)
        com.blaineam.haven.core.CircleLock.init(this)   // cheap; avoids an uninit access during first compose
        com.blaineam.haven.core.CircleDeletion.init(this)  // read by the first feed compose (feedCircles) — before the engine boot's own init
        com.blaineam.haven.core.AvatarStore.init(this)  // photo avatars for feed/people/story-tray
        com.blaineam.haven.core.ScheduledStore.init(this)  // load + fire any due scheduled posts
        com.blaineam.haven.core.CircleSettings.init(this)  // per-circle save/optimize/retention overrides
        com.blaineam.haven.core.HiddenStore.init(this)     // posts the user hid from their own feed
        com.blaineam.haven.core.RelayNudge.init(this)      // per-circle "relay nudge dismissed" flags
        com.blaineam.haven.core.PhotoNudge.init(this)      // when "add your photo" was last waved away
        com.blaineam.haven.core.AppearancePrefs.init(this)  // per-device palette (appearance.palette) before first compose
        com.blaineam.haven.core.MultiCircleHint.init(this)  // one-time "press and hold Post" tip state
        com.blaineam.haven.core.LowDataMonitor.init(this)  // classify the link before anything sends
        com.blaineam.haven.support.RatingManager.recordLaunch(this)  // rating gates: one cold start
        SyncWorker.schedule(this)
        com.blaineam.haven.core.QaStats.mark("app_created")
    }
}

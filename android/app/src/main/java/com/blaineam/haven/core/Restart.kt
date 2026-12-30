package com.blaineam.haven.core

import android.content.Context
import android.content.Intent

/**
 * "Start over": wipe identity, profile, contacts, engine state and media, then relaunch the
 * app from a clean process so every singleton is rebuilt with a fresh identity (parity with the
 * iOS "Erase everything & start over"). A full process restart is the simplest way to guarantee
 * no stale in-memory account/engine survives.
 */
/// Every store wiped below commits SYNCHRONOUSLY (`commit()`, not `apply()`), and it has to.
/// `apply()` queues the write and relies on the framework flushing it at a lifecycle boundary —
/// but [restartApp] ends the process with `Runtime.exit(0)`, which skips that flush entirely. So
/// the wipe raced the exit and routinely lost: `onboarded` stayed true in prefs, and "start over"
/// came back to the old identity's app with no welcome screen. Blocking here is correct — this is
/// a one-shot teardown, and the process is about to die anyway.
/** Every best-effort wipe that is NOT the identity stores (those go first and must not be best-effort). */
internal fun wipeAllButIdentity(context: Context) {
    runCatching { ProfileStore.get(context).reset() }
    runCatching { HavenNet.reset() }
    runCatching { LocalMedia.clear() }
    // Persistent side stores the engine/profile reset didn't cover — clear them too so nothing from the
    // old identity survives the wipe (in-memory state is gone via the hard process restart below).
    runCatching { AvatarStore.clear() }
    // Conversations we published to the system's Direct Share row live OUTSIDE our prefs and files —
    // a wipe that leaves them behind leaves the old account's friends listed in every app's share sheet.
    runCatching { ShareShortcuts.removeAll(context) }
    runCatching { CircleLock.reset() }
    runCatching { RelayNudge.reset() }
    runCatching { PhotoNudge.reset() }
    runCatching { CircleRemovals.clear() }
    runCatching { MultiPostGroups.clear() }
    runCatching { ContactRemovals.clear() }
    runCatching { CircleDeletion.clear() }
    runCatching { Presign.reset() }
    runCatching { SelfSyncCoordinator.reset() }
    // THE DEVICE IDENTITY MUST GO TOO — this is not optional and it is not cosmetic.
    //
    // "Start over" that keeps the device id produces a device whose id is unchanged while its
    // ACCOUNT is new, and every peer still maps that device to the OLD account. Their frames then
    // fail the declared-vs-signer check and are dropped as forgeries ("transport device X maps to
    // <old acct>, signer is <new acct>"), so calls hang up the instant they are answered, and media
    // sealed under it can never be opened by anyone. A reset that leaves a colliding identity behind
    // is worse than no reset at all, because the collision is invisible and outlives the app.
    //
    // These clears are also why they must be synchronous (see the note above): the seed surviving a
    // wipe is exactly what recreates the same device id on next launch.
    runCatching { DeviceKeyStore.clear() }
    runCatching { DeviceCredentialStore.clear() }
    runCatching { DeviceRosterManager.clear() }
    runCatching { SelfSyncKeyStore.clear() }
    // The node ticket is the device's published address, derived from the key we just destroyed.
    // Leaving the file behind re-advertises an identity that no longer exists.
    runCatching { java.io.File(context.applicationContext.filesDir, "node-ticket.txt").delete() }
}

/**
 * Delete EVERY remaining preference file and app-private data directory, best-effort. The recovery screen's
 * erase needs this: the engine never booted there, so [wipeAllButIdentity]'s engine-dependent resets
 * (contacts, DMs, relays, seen-sets…) are no-ops, and leaving them would graft the OLD account's data
 * onto the brand-new identity created on the next launch.
 */
internal fun wipeAppStorageWith(listPrefs: () -> List<String>, deletePrefs: (String) -> Unit, dirs: List<java.io.File>) {
    runCatching { listPrefs().forEach { runCatching { deletePrefs(it) } } }
    // The erase marker lives in one of these dirs and must survive until the very last step.
    dirs.forEach { d -> runCatching { d.listFiles()?.forEach { if (it.name != IdentityErase.MARKER) it.deleteRecursively() } } }
}

internal fun wipeAppStorage(context: Context) {
    val app = context.applicationContext
    wipeAppStorageWith(
        listPrefs = {
            java.io.File(app.dataDir, "shared_prefs").listFiles().orEmpty()
                .map { it.name }.filter { it.endsWith(".xml") }.map { it.removeSuffix(".xml") }
        },
        deletePrefs = { app.deleteSharedPreferences(it) },
        dirs = listOf(app.filesDir, app.cacheDir, app.noBackupFilesDir, java.io.File(app.dataDir, "databases")),
    )
}

/**
 * Settings "Start over". The identity erase (seed + seedless grant) is not best-effort and runs first behind an
 * fsynced marker; the heavy wipe of everything else happens in the FRESH process after the restart, which
 * verifies it before deleting the marker (see [IdentityErase]).
 * @return false when the identity could not be erased (nothing restarted; the app keeps running).
 */
fun startOver(context: Context): Boolean = startOverGuarded(
    begin = { IdentityGate.tryBeginErase() },
    end = { IdentityGate.endErase() },
    run = {
        // The old identity's push token leaves the relay while its key can still sign (bounded, best effort).
        runCatching { Thread { runCatching { HavenNet.unregisterPushForErase(context) } }.apply { start() }.join(5000) }
        IdentityErase.run(
            dir = context.applicationContext.noBackupFilesDir,
            eraseIdentity = { HavenCore.get(context).reset() },   // clears the grant AND the seed; throws on failure
            wipeRest = { wipeAllButIdentity(context) },
            restart = { restartApp(context, halt = true) },
        )
    },
)

/** Phase 1 of Start over holds the process-wide erasing flag, so no worker boots an engine mid-erase. */
internal fun startOverGuarded(begin: () -> Boolean, end: () -> Unit, run: () -> Boolean): Boolean {
    if (!begin()) return false
    var ok = false
    try { ok = run() } finally { if (!ok) end() }   // on success the process ends; the fresh one owns the rest
    return ok
}

/** Relaunch the app from a clean process (used after adopting a transferred identity). */
fun restartApp(context: Context, halt: Boolean = false) {
    val ctx = context.applicationContext
    val intent = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
        ?.apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK) }
    // No launch intent (or a background start the system refuses) must not stop the process from ending.
    if (intent != null) runCatching { ctx.startActivity(intent) }
    // halt skips shutdown hooks, so nothing can rewrite a store file we just deleted on the way out.
    if (halt) Runtime.getRuntime().halt(0) else Runtime.getRuntime().exit(0)
}

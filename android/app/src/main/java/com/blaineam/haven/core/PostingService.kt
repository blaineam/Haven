package com.blaineam.haven.core

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.blaineam.haven.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Keeps Haven going from the tap on Post until the post is through, with a notification that says how far it is. Android
 * may otherwise freeze or end an app soon after it leaves the screen (with "Stay connected" off), in the middle of a video.
 *
 * Type `dataSync`: it processes and uploads files the person just chose, which is what that type is for and what Haven
 * already declares on Google Play. Started only by that tap, ended when there is nothing left to do or nobody to take it.
 * Six hours a day is the most Android 15 gives; whatever is left goes on in [SyncWorker] or when Haven is opened.
 */
class PostingService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var running = false
    private var wake: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) { leave(); return START_NOT_STICKY }
        try {
            startForeground(NOTIF_ID, notification(getString(R.string.posting_preparing), 0f), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } catch (e: Exception) {
            // Not allowed now, or today's time is used up. The post is safe: the worker and the next open go on with it.
            Log.w(TAG, "foreground start refused (${e.javaClass.simpleName})")
            stopSelf()
            return START_NOT_STICKY
        }
        if (!running) { running = true; scope.launch { watch() } }
        return START_NOT_STICKY
    }

    private suspend fun watch() {
        EngineBoot.background { HavenNet.init(applicationContext); HavenNet.start(); PostOutbox.resume() }
        var hadVideos = false; var total = 0; var quiet = 0
        var last: List<Any?> = emptyList(); var lastMoved = System.currentTimeMillis()
        var shown = 0f; var said = ""
        while (true) {
            stayAwake()
            val outbox = PostOutbox.posts.value
            val preparing = outbox.count { it.hold == null }
            val p = HavenNet.authoredUploads.value
            val files = p.mediaPendingByCircle.entries.sumOf { (c, n) -> if (HavenNet.circleHasRelay(c)) n else 0 }
            val events = p.pendingByCircle.entries.sumOf { (c, n) -> if (HavenNet.circleHasRelay(c)) n else 0 }
            val video = MediaProcessing.videoProgress
            if (video != null) hadVideos = true
            total = maxOf(total, files)
            val seen = listOf(preparing, files, events, video?.percent, HeldPostStore.progressVersion.intValue)
            val now = System.currentTimeMillis()
            if (seen != last) { last = seen; lastMoved = now }
            val end = PostingEnd.now(preparing, outbox.size - preparing, files, events, now - lastMoved,
                answering = HavenNet.internetActive.value, open = HavenNet.isForeground)
            // Between one step and the next there is a moment with nothing queued.
            quiet = if (end == PostingEnd.State.GO_ON) 0 else quiet + 1
            if (quiet >= 3) { Log.i(TAG, "over: $end"); leave(); return }
            shown = maxOf(shown, PostingEnd.fraction(video?.fraction, hadVideos, files, total))
            val line = getString(when {
                video != null -> R.string.posting_compressing
                preparing > 0 -> R.string.posting_preparing
                !HavenNet.internetActive.value -> R.string.posting_waiting
                else -> R.string.posting_uploading
            })
            val key = "$line ${(shown * 100).toInt()}"
            if (key != said) {
                said = key
                getSystemService(NotificationManager::class.java)?.notify(NOTIF_ID, notification(line, shown))
            }
            delay(1_000)
        }
    }

    /** The processor keeps running with the screen off. Renewed while there is work, so it can never be left held. */
    private fun stayAwake() {
        val w = wake ?: (getSystemService(PowerManager::class.java) ?: return)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "haven:posting").apply { setReferenceCounted(false) }.also { wake = it }
        runCatching { w.acquire(30_000) }
    }

    /** Everything stays where it is and goes on later. */
    private fun leave() {
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
    }

    /** Android 15: the day's six hours are over. It must be gone within seconds. */
    override fun onTimeout(startId: Int, fgsType: Int) { Log.w(TAG, "time limit"); leave() }

    override fun onDestroy() {
        scope.cancel()
        runCatching { if (wake?.isHeld == true) wake?.release() }
        super.onDestroy()
    }

    private fun notification(line: String, done: Float): Notification {
        val open = packageManager.getLaunchIntentForPackage(packageName) ?: Intent()
        val stop = Intent(this, PostingService::class.java).setAction(STOP)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        return NotificationCompat.Builder(this, channel(this))
            .setSmallIcon(NotificationBrand.SMALL_ICON).setColor(NotificationBrand.accent())
            .setContentTitle(getString(R.string.posting_title)).setContentText(line)
            .setProgress(100, (done * 100).toInt(), done <= 0f)
            .setOngoing(true).setOnlyAlertOnce(true).setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(PendingIntent.getActivity(this, 0, open, flags))
            .addAction(0, getString(R.string.posting_pause), PendingIntent.getService(this, 1, stop, flags))
            .build()
    }

    companion object {
        private const val TAG = "PostingService"
        private const val CHANNEL = "haven.posting"
        private const val NOTIF_ID = 43
        private const val STOP = "com.blaineam.haven.POSTING_STOP"

        private fun channel(ctx: Context): String {
            ctx.getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL, ctx.getString(R.string.posting_channel), NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
            return CHANNEL
        }

        /** Someone tapped Post on something with photos or videos in it. Only from the screen. */
        fun start(ctx: Context) {
            runCatching { ContextCompat.startForegroundService(ctx, Intent(ctx, PostingService::class.java)) }
                .onFailure { Log.w(TAG, "start refused: ${it.javaClass.simpleName}") }
        }

        /** A post cannot go on without its author, who has left. */
        fun tellAuthor(ctx: Context, id: Int) {
            val open = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: Intent()
            val n = NotificationCompat.Builder(ctx, channel(ctx))
                .setSmallIcon(NotificationBrand.SMALL_ICON).setColor(NotificationBrand.accent())
                .setContentTitle(ctx.getString(R.string.posting_needs_you)).setContentText(ctx.getString(R.string.posting_open_to_finish))
                .setAutoCancel(true)
                .setContentIntent(PendingIntent.getActivity(ctx, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
                .build()
            ctx.getSystemService(NotificationManager::class.java)?.notify(id, n)
        }
    }
}

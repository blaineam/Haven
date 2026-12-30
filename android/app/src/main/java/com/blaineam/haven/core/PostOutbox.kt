package com.blaineam.haven.core

import android.content.Context
import android.net.Uri
import android.util.Log
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import com.blaineam.haven.BuildConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import uniffi.haven_ffi.TrackRefFfi
import java.io.File
import java.util.UUID

/**
 * The files a picked photo or video is made ready from, kept until it is: the picker's own grant to read them ends with
 * the process. Camera originals as they are, location and all; they never leave the device from here, are in no backup
 * (docs in `data_extraction_rules.xml`), and go the moment the small copy exists.
 */
internal class PostingFiles(private val root: File) {
    private fun dir(token: String): File? {
        val name = token.removePrefix(PendingAttachment.PREFIX)
        // A name of our own making; never a path.
        if (!PendingAttachment.isPending(token) || runCatching { UUID.fromString(name) }.isFailure) return null
        return File(root, name)
    }

    fun place(token: String, video: Boolean, copy: (java.io.OutputStream) -> Unit): File? {
        val d = dir(token) ?: return null
        return runCatching {
            d.mkdirs()
            // Half a copy must never look like a whole one after a kill.
            val part = File(d, "part")
            part.outputStream().use { copy(it); it.fd.sync() }
            check(part.length() > 0)
            File(d, if (video) "source.video" else "source.image").also { check(part.renameTo(it)) }
        }.onFailure { Log.w("PostOutbox", "could not keep a picked file: ${it.message}"); d.deleteRecursively() }.getOrNull()
    }
    fun source(token: String): File? = dir(token)?.listFiles()?.firstOrNull { it.name.startsWith("source.") }
    fun work(token: String): File? = dir(token)?.let { File(it, "pieces") }
    fun drop(token: String) { dir(token)?.deleteRecursively() }
    /** Everything no waiting post needs: drafts that were never sent. */
    fun sweep(keep: Set<String>) {
        val names = keep.map { it.removePrefix(PendingAttachment.PREFIX) }.toSet()
        root.listFiles()?.forEach { if (it.name !in names) it.deleteRecursively() }
    }
}

/** What came of making one item ready. */
sealed class Prepared {
    data class Ready(val refs: List<String>) : Prepared()
    /** It could not be read, or was refused. */
    data object Missing : Prepared()
    /** A video that could not be made smaller. */
    data object TooLarge : Prepared()
}

/**
 * Posts on their way out whose photos or videos are not ready yet. Tapping Post puts one here, and from then on it needs
 * nobody: it is prepared, sealed and handed to the upload queue, now or after a restart. Apple `PostOutbox` parity.
 */
object PostOutbox {
    private const val PREFS = "haven.outbox"
    private const val TAG = "PostOutbox"

    /** Observable: the feed shows these above everything else. */
    val posts = mutableStateOf<List<OutgoingPost>>(emptyList())
    /** Videos in a draft that could not be made smaller: asked about once the post is sent. */
    val failed = mutableStateListOf<String>()

    private lateinit var appContext: Context
    private lateinit var files: PostingFiles
    private var scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lock = Any()
    /** Items being made ready in this run of the app. */
    private val active = HashSet<String>()
    private val drafts = HashMap<String, (List<String>) -> Unit>()
    private val finishing = HashSet<String>()
    /** Items their author took back while they were being made ready: whoever works on one stops, and nothing is asked. */
    private val takenBack = HashSet<String>()
    private fun isTakenBack(token: String) = synchronized(lock) { token in takenBack }
    /** One at a time: a phone has few encoders, and each video takes all of one. */
    private val turn = Mutex()

    /** Swapped by the JVM tests, which have no codecs. */
    internal var prepare: suspend (File, OutgoingPost?, Context, File?, stopped: () -> Boolean) -> Prepared = ::prepareFile

    @Synchronized
    fun init(context: Context) {
        appContext = context.applicationContext
        files = PostingFiles(File(appContext.filesDir, "haven-posting"))
        val raw = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("posts", null)
        val kept = runCatching { JSONArray(raw ?: "[]") }.getOrDefault(JSONArray())
        val read = (0 until kept.length()).mapNotNull { OutgoingPost.fromJson(kept.getJSONObject(it)) }
        synchronized(lock) {
            val have = posts.value.map { it.id }.toSet()
            posts.value = read.filterNot { it.id in have } + posts.value
            files.sweep(posts.value.flatMap { it.tokens }.toSet() + active)
        }
    }

    val hasWork: Boolean get() = posts.value.any { it.hold == null }
    /** Ready files that no post names yet. No clean-up may take them. */
    val refs: List<String> get() = posts.value.flatMap { it.media }.filterNot(PendingAttachment::isPending)

    // ---- from the composer ----

    /**
     * Take these picks: each gets its place at once, and is copied and made ready from here on, whatever happens to the
     * screen it was picked on. [land] puts what comes of it into the draft; once the post is sent it goes there instead.
     */
    fun pick(uris: List<Uri>, isVideo: (Uri) -> Boolean, open: (Uri) -> java.io.InputStream?, highQuality: Boolean,
             circleId: String, land: (token: String, refs: List<String>) -> Unit): List<String> {
        val tokens = uris.map { PendingAttachment.token() }
        synchronized(lock) { tokens.forEach { t -> active += t; drafts[t] = { refs -> land(t, refs) } } }
        scope.launch {
            val kept = uris.zip(tokens).map { (uri, token) ->
                runCatching { files.place(token, isVideo(uri)) { out -> open(uri)?.use { it.copyTo(out) } } }.getOrNull()
            }
            for ((token, file) in tokens.zip(kept)) work(token, file, highQuality, circleId)
        }
        return tokens
    }

    fun send(body: String, media: List<String>, music: TrackRefFfi?, retentionSecs: Long?, highQuality: Boolean,
             circleIds: List<String>, nowMs: Long = System.currentTimeMillis()): OutgoingPost {
        val lost = media.any { it in failed }
        val p = OutgoingPost(UUID.randomUUID().toString(), body, media,
            circleIds.distinct().mapIndexed { i, c -> OutgoingPost.Target(c, nowMs + i) },
            music, retentionSecs, highQuality, hold = if (lost) OutgoingPost.Hold.FULL_SIZE else null)
        synchronized(lock) {
            posts.value = posts.value + p
            p.tokens.forEach { drafts.remove(it) }
            save()
        }
        failed.removeAll(media)
        resume()
        return p
    }

    // ---- going on ----

    /** Take up whatever is not being worked on: at start, when Haven is opened, in the background worker. */
    fun resume() {
        if (!this::appContext.isInitialized) return
        for (p in posts.value) {
            if (p.hold != null) continue
            for (t in p.tokens) {
                if (!synchronized(lock) { active.add(t) }) continue
                scope.launch { work(t, files.source(t), p.highQuality, p.targets.first().circleId) }
            }
            if (p.ready) scope.launch { finish(p.id) }
        }
    }

    private suspend fun work(token: String, file: File?, highQuality: Boolean, circleId: String) = turn.withLock {
        if (isTakenBack(token)) { files.drop(token); return@withLock }   // before it was even copied
        val post = posts.value.firstOrNull { token in it.media }
            // In a draft: only what the picker knew.
            ?: OutgoingPost("", "", emptyList(), listOf(OutgoingPost.Target(circleId, 0)), highQuality = highQuality)
        val got = if (file == null) Prepared.Missing
            else runCatching { prepare(file, post, appContext, files.work(token)) { isTakenBack(token) } }
                .getOrElse { if (it is kotlinx.coroutines.CancellationException) throw it; Log.w(TAG, "preparing failed: ${it.message}"); Prepared.Missing }
        if (isTakenBack(token)) { synchronized(lock) { active -= token }; files.drop(token); return@withLock }
        when (got) {
            is Prepared.Ready -> land(token, got.refs)
            Prepared.Missing -> land(token, emptyList())
            Prepared.TooLarge -> {
                synchronized(lock) { active -= token }
                val asked = update({ token in it.media }) { it.copy(hold = OutgoingPost.Hold.FULL_SIZE) }
                if (asked != null) tellAuthor(asked) else withContext(Dispatchers.Main) { failed.add(token) }
            }
        }
    }

    private suspend fun land(token: String, refs: List<String>) {
        val draft = synchronized(lock) { active -= token; drafts.remove(token) }
        val post = update({ token in it.media }) { it.landed(token, refs) }
        files.drop(token)
        if (post == null) { withContext(Dispatchers.Main) { draft?.invoke(refs) }; return }
        if (post.hold != null) tellAuthor(post)
        if (post.ready) finish(post.id)
    }

    /** Everything is ready: seal it, once for each circle, and hand it on. */
    private suspend fun finish(id: String) {
        if (!synchronized(lock) { finishing.add(id) }) return
        try {
            var p = posts.value.firstOrNull { it.id == id }?.takeIf { it.ready } ?: return
            if (p.isEmpty) { remove(id); return }
            HavenNet.sealMediaForCircles(p.targets.map { it.circleId }, p.media)
            for (t in p.targets) {
                if (t.done) continue
                p = when (val r = HavenNet.postOnce(t.circleId, p.body, p.media, p.music, p.retentionSecs?.toULong(), t.createdAt.toULong())) {
                    HavenNet.PostedOnce.NotNow -> return   // the next `resume` goes on with the circles that are left
                    HavenNet.PostedOnce.CircleGone -> update({ it.id == id }) { it.done(t.circleId, null) }
                    is HavenNet.PostedOnce.Posted -> update({ it.id == id }) { it.done(t.circleId, r.eventId) }
                        // Taken back in the moment it went out.
                        ?: run { HavenNet.unsendPost(t.circleId, r.eventId); null }
                } ?: return   // discarded meanwhile
            }
            val members = p.targets.mapNotNull { t -> t.eventId?.let { MultiPostGroups.Member(t.circleId, it) } }
            if (members.size > 1) runCatching { MultiPostGroups.register(members) }
            remove(id)
        } finally { synchronized(lock) { finishing -= id } }
    }

    private fun update(which: (OutgoingPost) -> Boolean, change: (OutgoingPost) -> OutgoingPost): OutgoingPost? = synchronized(lock) {
        val old = posts.value.firstOrNull(which) ?: return null
        val new = change(old)
        posts.value = posts.value.map { if (it.id == old.id) new else it }
        save()
        new
    }
    private fun remove(id: String) = synchronized(lock) {
        posts.value.firstOrNull { it.id == id }?.tokens?.forEach(files::drop)
        posts.value = posts.value.filterNot { it.id == id }
        save()
    }

    // ---- what its author says ----

    /** Post it the way it is now ([fullSize]: with the video that could not be made smaller), or try again. */
    fun goOn(id: String, fullSize: Boolean = false) {
        update({ it.id == id }) { it.copy(hold = null, fullSize = it.fullSize || fullSize) } ?: return
        PostingService.start(appContext)
        resume()
    }
    /** Gone, wherever it was: nothing goes on being made or sent, and circles it has reached lose it again. */
    fun discard(id: String) {
        val p = synchronized(lock) {
            val p = posts.value.firstOrNull { it.id == id } ?: return
            takenBack += p.tokens
            p.tokens.forEach { drafts.remove(it) }
            remove(id)
            p
        }
        failed.removeAll(p.tokens)
        for (t in p.targets) t.eventId?.let { HavenNet.unsendPost(t.circleId, it) }
    }

    /** Haven is open again with something still on its way: Android may have ended what kept it going, or the person did. */
    fun opened(context: Context) {
        if (hasWork) PostingService.start(context)
        resume()
    }
    /** Taken out of a draft before it was sent. */
    fun forget(token: String) {
        synchronized(lock) { drafts.remove(token); if (token in active) takenBack += token }
        failed.remove(token)
        files.drop(token)
    }

    /** A small picture of an item that is still being made ready. Not on main. */
    fun still(token: String, side: Int = 360): android.graphics.Bitmap? {
        val f = (if (this::files.isInitialized) files.source(token) else null) ?: return null
        return runCatching {
            if (f.name == "source.video") android.media.MediaMetadataRetriever().use { r ->
                r.setDataSource(f.absolutePath)
                r.getScaledFrameAtTime(0, android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC, side, side)
            } else loadAndDownscale(appContext, Uri.fromFile(f), maxDim = side, quality = 70)
                ?.let { android.graphics.BitmapFactory.decodeByteArray(it, 0, it.size) }
        }.getOrNull()
    }

    private fun tellAuthor(p: OutgoingPost) {
        if (HavenNet.isForeground) return
        runCatching { PostingService.tellAuthor(appContext, p.id.hashCode()) }
    }

    /** Work through what is here, for as long as [ms] allows: the background worker, which Android ends after ten minutes. */
    suspend fun finishWithin(ms: Long) {
        val until = System.currentTimeMillis() + ms
        resume()
        while (hasWork && System.currentTimeMillis() < until) delay(1_000)
    }

    fun wipe() {
        synchronized(lock) { posts.value = emptyList(); drafts.clear(); save() }
        failed.clear()
        if (this::files.isInitialized) files.sweep(emptySet())
    }

    private fun save() {
        if (!this::appContext.isInitialized) return
        val a = JSONArray(); posts.value.forEach { a.put(it.toJson()) }
        // commit(): once Post is tapped it must be on disk, whatever happens next.
        appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("posts", a.toString()).commit()
    }

    private suspend fun prepareFile(file: File, post: OutgoingPost?, context: Context, work: File?, stopped: () -> Boolean): Prepared {
        val circle = post?.targets?.firstOrNull()?.circleId ?: HavenNet.activeCircle.value
        val uri = Uri.fromFile(file)
        return MediaProcessing.processing {
            if (file.name != "source.video") {
                val jpeg = if (post?.highQuality == true && Entitlement.canUseHighQuality())
                    loadAndDownscale(context, uri, maxDim = PlusPolicy.HQ_STILL_LONG_EDGE, quality = PlusPolicy.HQ_STILL_JPEG_QUALITY)
                else loadAndDownscale(context, uri)
                return@processing jpeg?.let { Prepared.Ready(listOf(LocalMedia.store(circle, it))) } ?: Prepared.Missing
            }
            var tooLarge = false
            for (go in 1..2) {
                tooLarge = false
                val v = LocalMedia.prepareVideo(context, uri, circle, maxSeconds = PlusPolicy.videoLimitSeconds(Entitlement.tier),
                    look = if (post?.highQuality == true && Entitlement.canUseHighQuality()) VideoLook.HIGH else VideoLook.STANDARD,
                    // Thrown out of the encoder at its next frame: every step after it stops the same way.
                    onProgress = { if (it != null && stopped()) throw kotlinx.coroutines.CancellationException("taken back"); MediaProcessing.report(it) },
                    work = work,
                    refuseFullSize = { if (stopped()) true else if (post?.fullSize == true) false else { tooLarge = true; true } })
                if (stopped()) return@processing Prepared.Missing
                if (!v.isEmpty) return@processing Prepared.Ready(v.mediaRefs)
                if (!tooLarge) return@processing Prepared.Missing
                if (go == 1) delay(2_000)   // another app may have had the encoder
            }
            Prepared.TooLarge
        }
    }

    /** JVM tests: forget this process, keep the disk. */
    internal fun forgetForTest() {
        check(BuildConfig.DEBUG)
        scope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        synchronized(lock) { posts.value = emptyList(); active.clear(); drafts.clear(); finishing.clear(); takenBack.clear() }
        failed.clear()
        prepare = ::prepareFile
    }
}

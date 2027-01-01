package com.blaineam.haven.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.rememberUpdatedState
import uniffi.haven_ffi.TrackRefFfi
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddReaction
import androidx.compose.material.icons.filled.ArrowCircleUp
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MusicNote
import androidx.compose.material.icons.filled.PersonAdd
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.Timer
import androidx.compose.material.icons.filled.VerifiedUser
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.AccessTime
import androidx.compose.material.icons.filled.HourglassEmpty
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material.icons.filled.WifiOff
import androidx.compose.material.icons.filled.PlayCircle
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
// NOT `filled.Image` — that extension property collides with the `Image` composable this file calls
// on nearly every screen. `Photo` is the same glyph family and unambiguous.
import androidx.compose.material.icons.filled.Photo
import androidx.compose.material.icons.filled.Videocam
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.automirrored.filled.Chat
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.ui.platform.testTag
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.geometry.Offset
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.viewinterop.AndroidView
import com.blaineam.haven.R
import androidx.compose.material.icons.filled.AddPhotoAlternate
import androidx.compose.material.icons.filled.Gif
import androidx.compose.material.icons.filled.Hd
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Download
import androidx.compose.foundation.lazy.grid.items as gridItems
import com.blaineam.haven.core.DEFAULT_CIRCLE
import com.blaineam.haven.core.HavenNet
import com.blaineam.haven.core.LocalMedia
import com.blaineam.haven.core.ProfileStore
import com.blaineam.haven.core.PendingAttachment
import com.blaineam.haven.core.PendingRequest
import com.blaineam.haven.core.SyncMetrics
import com.blaineam.haven.core.SyncBadgeState
import com.blaineam.haven.core.loadAndDownscale
import com.blaineam.haven.core.nowMs
import kotlinx.coroutines.launch
import uniffi.haven_ffi.CircleUpgradeOffer
import uniffi.haven_ffi.FeedItemFfi

/** The Circle (feed) — real posts from the shared engine, a composer, and pending requests. */
@Composable
fun CircleScreen(onAddFriend: () -> Unit) {
    val context = LocalContext.current
    var draft by remember { mutableStateOf("") }
    // Staged media for the next post — photos/videos AND a `geo:` location ref (multi-attach, iOS parity).
    val pendingMedia = remember { androidx.compose.runtime.mutableStateListOf<String>() }
    var limitHit by remember { mutableStateOf<com.blaineam.haven.core.Limit?>(null) }
    var highQuality by remember { mutableStateOf(false) }   // per post; the paid tier only
    limitHit?.let { LimitSheet(it, onDismiss = { limitHit = null }) }
    var pendingMusic by remember { mutableStateOf<uniffi.haven_ffi.TrackRefFfi?>(null) }
    var showMusicDialog by remember { mutableStateOf(false) }
    var showPostGif by remember { mutableStateOf(false) }
    // Content shared into Haven from another app no longer lands here. It used to silently prefill
    // this composer, which meant a share always became a post in whatever circle happened to be
    // active — there was no way to send it to one person. RootScreen now raises ShareRouteSheet,
    // which asks where it should go (post / story / conversation) and sends it from there.
    val profile = remember { com.blaineam.haven.core.ProfileStore.get(context) }
    val version by HavenNet.feedVersion          // recompose when the feed changes
    val circlesVersion by HavenNet.circlesVersion
    val active by HavenNet.activeCircle
    val circleSettingsVersion by com.blaineam.haven.core.CircleSettings.version
    val showHidden by com.blaineam.haven.core.HiddenStore.showHidden
    val hiddenCount = com.blaineam.haven.core.HiddenStore.hidden.size
    // Viewing a circle's feed is the purge hook: really drop expired events + GC their media blobs
    // (throttled inside — once per circle per app session).
    LaunchedEffect(active) { HavenNet.maybePurgeExpiredMedia(active) }
    // Repair an account that was imported into twice, without being asked. Once per session, and a
    // no-op when nothing is duplicated — the rule is shared with iOS (PostDedupe).
    LaunchedEffect(active, version) { HavenNet.sweepDuplicateImportsOnce(active) }
    // The feed read (`engine.feed` decodes + re-opens every envelope in the circle) runs OFF the main
    // thread. It used to run inside `remember` during composition, so every feedVersion bump — each
    // ingest burst, media landing, periodic tick — decoded the whole circle on the UI thread.
    // produceState keeps the last list while a re-read runs (no flash on a version bump); it is
    // tagged with its circle so switching circles never shows the previous circle's posts.
    // The keys feed ONE conflated reader (see conflatedReads): a version bump mid-read queues a
    // single follow-up read instead of cancelling this one — a cancelled feed() kept decoding in
    // JNI anyway, its result was dropped, and during a backlog nothing was ever published.
    val feedKey = rememberUpdatedState(FeedReadKey(version, active, profile.retentionDays, circleSettingsVersion,
        circlesVersion, HavenNet.blocked.size, showHidden, hiddenCount))
    val feedRead by androidx.compose.runtime.produceState(initialValue = "" to emptyList<FeedItemFfi>()) {
        com.blaineam.haven.core.conflatedReads(androidx.compose.runtime.snapshotFlow { feedKey.value },
            read = { key ->
                val t0 = android.os.SystemClock.uptimeMillis()
                readFeed(key.circle, key.showHidden).also {
                    // DEBUG launch timeline: how long the first feed decode that HAD posts took.
                    if (it.isNotEmpty()) com.blaineam.haven.core.QaStats.phase("first_nonempty_feed_read",
                        android.os.SystemClock.uptimeMillis() - t0)
                }
            },
            publish = { key, list -> value = key.circle to list })
    }
    val items: List<FeedItemFfi> = if (feedRead.first == active) feedRead.second else emptyList()
    // DEBUG qa dump (e2e `launch` step): the first composition that has feed items to show.
    if (items.isNotEmpty()) androidx.compose.runtime.SideEffect { com.blaineam.haven.core.QaStats.mark("first_feed_rendered") }
    val storyGroups = remember(items) { groupStories(items) }
    // Stories live in the tray, not the list. Unsent posts are gone too — a "Message unsent" tombstone
    // in the feed is clutter, not information (PostCard still renders it for a deep link / comment sheet).
    val computedPosts = remember(items) { items.filter { !it.story && !it.unsent } }
    // Only hand the LazyColumn a NEW list instance when the posts ACTUALLY changed. An incidental
    // feedVersion bump during a scroll (media backfill, a poster landing, a periodic tick) usually
    // recomputes an identical list; passing a fresh-but-equal instance re-diffs the LazyColumn and
    // nudges the scroll offset — the "position jumps around before settling" on fast flings.
    // (iOS FeedStore.refresh() `if items != filtered` guard.) The holder is a plain remembered array,
    // not snapshot state, so reusing the prior instance here has no recomposition side effect.
    val postsHolder = remember { arrayOfNulls<List<FeedItemFfi>>(1) }
    val posts = run {
        val last = postsHolder[0]
        if (last != null && last == computedPosts) last else { postsHolder[0] = computedPosts; computedPosts }
    }
    // Reports filed by ANY member — the circle's shared moderation signal, grouped per post.
    val reportsRead = rememberOffMain(version to active, emptyMap<String, List<uniffi.haven_ffi.ReportFfi>>()) { (_, c) -> HavenNet.reports(c) }
    val reportsByTarget = if (reportsRead.first?.second == active) reportsRead.second else emptyMap()
    var viewingStory by remember { mutableStateOf<Int?>(null) }
    var showStoryCamera by remember { mutableStateOf(false) }
    var showPostCamera by remember { mutableStateOf(false) }   // in-app camera capture for a post
    var disappearSecs by remember { mutableStateOf<ULong?>(null) }  // disappearing post (retention)
    var showDisappearMenu by remember { mutableStateOf(false) }
    var showSchedule by remember { mutableStateOf(false) }   // "send later" dialog
    // Composer audience (see ComposerAudience): the placeholder and Post pill name who a post here reaches.
    val audienceName = remember(active, circlesVersion) { HavenNet.circleName(active) }
    /** Something picked is still being made ready: the post waits for it by itself, the person doesn't. */
    fun sendLater(ids: List<String>): Boolean {
        if (pendingMedia.isNotEmpty()) com.blaineam.haven.core.PostingService.start(context)
        if (pendingMedia.none(PendingAttachment::isPending)) return false
        com.blaineam.haven.core.PostOutbox.send(draft.trim(), pendingMedia.toList(), pendingMusic, disappearSecs?.toLong(), highQuality, ids)
        com.blaineam.haven.core.MultiCircleHint.notePost()
        draft = ""; pendingMedia.clear(); pendingMusic = null; disappearSecs = null; highQuality = false
        return true
    }
    fun postNow() {
        if (sendLater(listOf(active))) return
        // The publish itself runs off main (HavenNet's author lane); the rating ask follows only a
        // post the engine actually accepted, back on main.
        HavenNet.post(active, draft.trim(), pendingMedia.toList(), pendingMusic, retentionSecs = disappearSecs,
            onPublished = { com.blaineam.haven.support.RatingManager.maybeAskAfterPublish(context) })
        com.blaineam.haven.core.MultiCircleHint.notePost()
        draft = ""; pendingMedia.clear(); pendingMusic = null; disappearSecs = null; highQuality = false
    }
    // Long-press on Post: author the SAME post once per chosen circle (HavenNet.postToCircles). The
    // active circle goes first. Attachments are sealed ONCE for every chosen circle up front, so the one
    // blob opens in each of them and is uploaded a single time.
    var showCirclesSheet by remember { mutableStateOf(false) }
    val postTargets = remember(circlesVersion) {
        MultiCircle.targets(HavenNet.feedCircles().map { PostTarget(it.id, HavenNet.circleName(it.id)) })
    }
    fun postToCircles(ids: List<String>) {
        if (sendLater(ids)) { com.blaineam.haven.core.MultiCircleHint.markShown(); return }
        val body = draft.trim(); val media = pendingMedia.toList(); val music = pendingMusic; val secs = disappearSecs
        HavenNet.postToCircles(ids, body, media, music, retentionSecs = secs,
            onPublished = { com.blaineam.haven.support.RatingManager.maybeAskAfterPublish(context) })
        com.blaineam.haven.core.MultiCircleHint.markShown()   // found the gesture — the tip is moot
        draft = ""; pendingMedia.clear(); pendingMusic = null; disappearSecs = null; highQuality = false
    }
    var cameraForPost by remember { mutableStateOf(false) }
    val camPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { grants ->
        if (grants[android.Manifest.permission.CAMERA] == true) { if (cameraForPost) showPostCamera = true else showStoryCamera = true }
    }
    fun openCamera(forPost: Boolean) {
        cameraForPost = forPost
        if (androidx.core.content.ContextCompat.checkSelfPermission(context, android.Manifest.permission.CAMERA)
            == android.content.pm.PackageManager.PERMISSION_GRANTED) { if (forPost) showPostCamera = true else showStoryCamera = true }
        else camPermission.launch(arrayOf(android.Manifest.permission.CAMERA, android.Manifest.permission.RECORD_AUDIO))
    }
    fun openStoryCamera() = openCamera(false)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(8)) { uris ->
        val cid = HavenNet.activeCircle.value
        // OFF the main thread: this callback arrives on the main looper, and each video here is a
        // full decode→encode→mux. Doing it inline froze the app until Android killed it.
        // Without the paid tier at most 10 per post (adding only; an over-cap draft still sends).
        val slots = com.blaineam.haven.core.Entitlement.mediaSlotsLeft(
            com.blaineam.haven.core.MediaVariants.displayRefs(pendingMedia.toList()).size, 0)
        if (uris.size > slots) limitHit = com.blaineam.haven.core.Limit.POST_MEDIA
        // Each pick gets its place at once and is made ready by the outbox, which outlives this screen: Post works right
        // away, and leaving the tab or the app no longer throws the work away.
        val app = context.applicationContext
        pendingMedia.addAll(com.blaineam.haven.core.PostOutbox.pick(uris.take(slots),
            isVideo = { com.blaineam.haven.core.isVideoUri(app, it) }, open = { app.contentResolver.openInputStream(it) },
            highQuality = highQuality, circleId = cid,
        ) { token, refs ->
            val at = pendingMedia.indexOf(token)
            if (at >= 0) { pendingMedia.removeAt(at); pendingMedia.addAll(at, refs) }
        })
    }
    // Location: best-effort current location → a geo: ref appended to the post (iOS parity).
    val locPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { grants ->
        if (grants.values.any { it }) com.blaineam.haven.core.LocationShare.currentRef(context)?.let { pendingMedia.add(it) }
    }
    fun attachLocation() {
        val coarse = androidx.core.content.ContextCompat.checkSelfPermission(context, android.Manifest.permission.ACCESS_COARSE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED
        if (coarse) com.blaineam.haven.core.LocationShare.currentRef(context)?.let { pendingMedia.add(it) }
        else locPermission.launch(arrayOf(android.Manifest.permission.ACCESS_COARSE_LOCATION))
    }

    HavenBackground {
        Column(Modifier.fillMaxSize().imePadding()) {
            // Title bar (compact — every vertical pixel counts on phones).
            //
            // The circle NAME is the only elastic thing here, and it must be the thing that gives.
            // It used to be measured first with the whole bar to spend, so a long name ("Android
            // Supremacy") took the width and left the status chip a few dp: "Connected" wrapped one
            // letter-pair per line and the bar grew to five text lines tall, with the add-friend
            // button pushed clean off the right edge. Weighting the switcher measures the status and
            // the button FIRST — they always get their intrinsic size — and hands the name whatever
            // is left, where it ellipsizes instead of pushing. The bar is then exactly as tall as its
            // tallest fixed child (the 40dp button), on any density or font scale.
            Row(
                Modifier.fillMaxWidth().padding(start = 20.dp, end = 12.dp, top = 10.dp, bottom = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CircleSwitcher(active, circlesVersion, Modifier.weight(1f))
                ConnectionDot()
                Box(
                    Modifier.size(40.dp).clip(CircleShape).clickable { onAddFriend() },
                    contentAlignment = Alignment.Center,
                ) { Icon(Icons.Filled.PersonAdd, stringResource(R.string.circle_add_friend_cd), tint = HavenTheme.pink) }
            }

            val lockV by com.blaineam.haven.core.CircleLock.version
            val locked = remember(active, lockV) { com.blaineam.haven.core.CircleLock.needsUnlock(active) }
            // A locked circle (unlocked for now or not) stays out of screenshots and the Recents thumbnail.
            SecureWhile(remember(active, lockV) { com.blaineam.haven.core.CircleLock.isLocked(active) }, "circle-lock")
            if (locked) {
                // A locked circle hides EVERYTHING in it — stories, posts and the composer — until unlock.
                Column(Modifier.fillMaxWidth().weight(1f).padding(32.dp),
                    horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                    Text("🔒", fontSize = 48.sp)
                    Spacer(Modifier.height(12.dp))
                    Text(stringResource(R.string.circle_locked_title), color = HavenTheme.textPrimary, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text(stringResource(R.string.circle_locked_message),
                        color = HavenTheme.textSecondary, fontSize = 13.sp, textAlign = TextAlign.Center)
                    Spacer(Modifier.height(16.dp))
                    BrandButton(text = stringResource(R.string.circle_unlock_button), modifier = Modifier.fillMaxWidth(0.6f)) {
                        (context as? androidx.fragment.app.FragmentActivity)?.let {
                            com.blaineam.haven.core.CircleLock.authenticate(it, active) {}
                        }
                    }
                }
            } else {
                // Exactly ONE post plays its video at a time — the one nearest the viewport centre
                // (iOS AudioCoordinator/centeredPostId parity). derivedStateOf so a scroll only
                // recomposes the two cards whose active-ness actually flipped, not the feed per frame.
                val feedState = androidx.compose.foundation.lazy.rememberLazyListState()
                val centeredPost by remember(feedState) {
                    androidx.compose.runtime.derivedStateOf {
                        val info = feedState.layoutInfo
                        val mid = (info.viewportStartOffset + info.viewportEndOffset) / 2
                        // Posts are the only items keyed by a String (their id) — the tray/banner
                        // items carry Compose's generated keys, so they can never become active.
                        info.visibleItemsInfo
                            .filter { it.key is String }
                            .minByOrNull { kotlin.math.abs(it.offset + it.size / 2 - mid) }
                            ?.key as? String
                    }
                }
                // Stories + pending scroll WITH the posts so there's maximum room to browse.
                BoxWithConstraints(Modifier.fillMaxWidth().weight(1f)) {
                // Wide canvases cap the single column and centre it (FeedColumn); phones keep 16dp.
                val feedPad = com.blaineam.haven.core.FeedColumn.horizontalPaddingDp(maxWidth.value).dp
                LazyColumn(
                    Modifier.fillMaxSize(),
                    state = feedState,
                    contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = feedPad, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(14.dp),
                ) {
                    item { StoriesTray(groups = storyGroups, onAddStory = { openStoryCamera() }, onOpen = { viewingStory = it }) }
                    if (HavenNet.pending.isNotEmpty()) item {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { HavenNet.pending.forEach { PendingCard(it) } }
                    }
                    // Renders nothing unless someone has offered to carry this circle onto an owned one.
                    item { CircleUpgradeBanner(active) }
                    // Renders nothing until the circle outgrows a pair and still has no relay of its own.
                    // The photo suggestion waits its turn behind it, so the two share a slot.
                    item { RelayNudgeBanner(active); PhotoNudgeBanner(active) }
                    // Mine, from the moment Post was tapped, while its videos are still being made smaller.
                    val going = com.blaineam.haven.core.PostOutbox.posts.value
                        .filter { p -> p.targets.any { it.circleId == active && !it.done } }.asReversed()
                    if (going.isNotEmpty()) item {
                        Column(verticalArrangement = Arrangement.spacedBy(14.dp)) { going.forEach { key(it.id) { OutgoingPostCard(it) } } }
                    }
                    if (posts.isEmpty()) item {
                        Column(Modifier.fillMaxWidth().height(260.dp).padding(24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                            Text(stringResource(R.string.circle_empty_title), color = HavenTheme.textPrimary, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                            Spacer(Modifier.height(8.dp))
                            Text(
                                if (HavenNet.contacts.isEmpty())
                                    stringResource(R.string.circle_empty_no_contacts)
                                else stringResource(R.string.circle_empty_has_contacts),
                                color = HavenTheme.textSecondary, fontSize = 14.sp, textAlign = TextAlign.Center,
                            )
                        }
                    } else items(posts, key = { it.id }) { post ->
                        // Reaching the OLDEST post we hold asks its author for the page before it —
                        // history arrives as it is read rather than all at once when someone is
                        // added. No-op once that cursor has been asked for (HavenNet keeps it).
                        if (post.id == posts.lastOrNull()?.id) {
                            LaunchedEffect(post.id) {
                                HavenNet.requestOlderHistory(active, post.createdAt)
                            }
                        }
                        PostCard(post, active, reportsByTarget[post.id].orEmpty(), videoActive = post.id == centeredPost)
                    }
                }
                }
            }

            if (!locked) {
            // Composer block follows the capped feed column on wide canvases (no-op on phones).
            Column(Modifier.widthIn(max = com.blaineam.haven.core.FeedColumn.MAX_DP.dp).fillMaxWidth().align(Alignment.CenterHorizontally)) {
            // Sits ABOVE the staged previews: while it is showing, the thumbnails for those items
            // don't exist yet, so this is the only thing telling you the attach is alive.
            // Once the post is sent it says so itself, in the feed.
            if (pendingMedia.any(PendingAttachment::isPending) || !com.blaineam.haven.core.PostOutbox.hasWork)
                MediaProcessingCard(Modifier.padding(horizontal = 16.dp))
            // Staged media preview (multiple photos/videos + a location pin), each removable.
            if (pendingMedia.isNotEmpty()) {
                androidx.compose.foundation.lazy.LazyRow(
                    Modifier.fillMaxWidth().padding(start = 16.dp, bottom = 6.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    // `displayRefs`, not the raw list: poster/original/thumb companions ride with
                    // their playable ref and would otherwise each draw their own tile.
                    val staged = com.blaineam.haven.core.MediaVariants.displayRefs(pendingMedia)
                    items(staged.size) { i ->
                        val ref = staged[i]
                        if (PendingAttachment.isPending(ref)) {
                            PendingTile(ref, 64.dp) { pendingMedia.remove(ref); com.blaineam.haven.core.PostOutbox.forget(ref) }
                        } else if (com.blaineam.haven.core.LocationShare.isLocation(ref)) {
                            Box {
                                Box(Modifier.size(64.dp).clip(RoundedCornerShape(12.dp)).background(HavenTheme.card),
                                    contentAlignment = Alignment.Center) {
                                    Icon(Icons.Filled.Place, stringResource(R.string.circle_location_cd), tint = HavenTheme.pink, modifier = Modifier.size(26.dp))
                                }
                                // White-on-black-scrim over the tile — not a theme surface.
                                Text("✕", color = Color.White, fontSize = 13.sp,
                                    modifier = Modifier.align(Alignment.TopEnd).padding(3.dp).clip(CircleShape)
                                        .background(Color.Black.copy(alpha = 0.6f)).clickable { pendingMedia.remove(ref) }
                                        .padding(horizontal = 6.dp, vertical = 1.dp))
                            }
                        } else {
                            // A staged video now shows its POSTER rather than a generic camera glyph —
                            // with several clips attached, identical icons gave no way to tell them apart.
                            ComposerAttachmentTile(active, ref, size = 64.dp) {
                                pendingMedia.removeAll(
                                    com.blaineam.haven.core.MediaVariants.companionRefs(ref, pendingMedia))
                            }
                        }
                    }
                }
            }
            // Staged music chip.
            pendingMusic?.let { m ->
                Row(Modifier.padding(start = 16.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Filled.MusicNote, null, tint = HavenTheme.pink, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.size(6.dp))
                    Text(stringResource(R.string.circle_music_chip_format, m.title, m.artist), color = HavenTheme.textPrimary, fontSize = 12.sp, maxLines = 1)
                    Spacer(Modifier.size(8.dp))
                    Text("✕", color = HavenTheme.textSecondary, fontSize = 14.sp,
                        modifier = Modifier.clickable { pendingMusic = null })
                }
            }
            // Composer options: camera · photo/video · music · disappearing (iOS parity).
            val gifSearch = com.blaineam.haven.core.Entitlement.offersGifSearch
            val slot = if (gifSearch) 36.dp else 40.dp   // one more button in the same row
            Row(Modifier.fillMaxWidth().padding(start = 8.dp, end = 8.dp, top = 2.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(slot).clip(CircleShape).clickable { openCamera(true) },
                    contentAlignment = Alignment.Center) { Icon(Icons.Filled.PhotoCamera, stringResource(R.string.circle_camera_cd), tint = HavenTheme.pink) }
                Box(Modifier.size(slot).clip(CircleShape).clickable {
                    val left = com.blaineam.haven.core.Entitlement.mediaSlotsLeft(
                        com.blaineam.haven.core.MediaVariants.displayRefs(pendingMedia.toList()).size, 0)
                    if (left > 0) picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                    else limitHit = com.blaineam.haven.core.Limit.POST_MEDIA
                }, contentAlignment = Alignment.Center) { Icon(Icons.Filled.AddPhotoAlternate, stringResource(R.string.circle_add_photo_video_cd), tint = HavenTheme.pink) }
                if (com.blaineam.haven.core.Entitlement.showsLocked || com.blaineam.haven.core.Entitlement.canUseHighQuality()) Box(Modifier.size(slot).clip(CircleShape).clickable {
                    if (com.blaineam.haven.core.Entitlement.canUseHighQuality()) highQuality = !highQuality else limitHit = com.blaineam.haven.core.Limit.PHOTO_QUALITY
                }, contentAlignment = Alignment.Center) {
                    Icon(Icons.Filled.Hd, stringResource(R.string.circle_high_quality_cd),
                        tint = if (highQuality) HavenTheme.pink else HavenTheme.textSecondary)
                }
                if (gifSearch) Box(Modifier.size(slot).clip(CircleShape).clickable { showPostGif = true }.testTag("klipy:postButton"),
                    contentAlignment = Alignment.Center) { Icon(Icons.Filled.Gif, stringResource(R.string.klipy_picker_button), tint = HavenTheme.pink) }
                Box(Modifier.size(slot).clip(CircleShape).clickable { showMusicDialog = true },
                    contentAlignment = Alignment.Center) { Icon(Icons.Filled.MusicNote, stringResource(R.string.circle_add_song_cd), tint = HavenTheme.pink) }
                Box(Modifier.size(slot).clip(CircleShape).clickable { attachLocation() },
                    contentAlignment = Alignment.Center) { Icon(Icons.Filled.Place, stringResource(R.string.circle_share_location_cd), tint = HavenTheme.pink) }
                Box(Modifier.size(slot).clip(CircleShape).clickable {
                    if ((draft.isNotBlank() || pendingMedia.isNotEmpty()) && pendingMedia.none(PendingAttachment::isPending)) showSchedule = true
                }, contentAlignment = Alignment.Center) { Icon(Icons.Filled.Schedule, stringResource(R.string.circle_schedule_send_cd), tint = HavenTheme.pink) }
                Spacer(Modifier.weight(1f))
                SyncStatusBadge(active)
                Box {
                    Row(Modifier.clip(CircleShape)
                        .background(if (disappearSecs != null) HavenTheme.pink.copy(alpha = 0.2f) else Color.Transparent)
                        .clickable { showDisappearMenu = true }.padding(horizontal = 10.dp, vertical = 7.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Filled.Timer, stringResource(R.string.circle_disappearing_cd),
                            tint = if (disappearSecs != null) HavenTheme.pink else HavenTheme.textSecondary, modifier = Modifier.size(18.dp))
                        if (disappearSecs != null) { Spacer(Modifier.size(4.dp)); Text(disappearLabel(disappearSecs!!, context), fontSize = 12.sp, color = HavenTheme.pink) }
                    }
                    DropdownMenu(expanded = showDisappearMenu, onDismissRequest = { showDisappearMenu = false }) {
                        listOf<Pair<String, ULong?>>(
                            stringResource(R.string.circle_disappear_off) to null, stringResource(R.string.circle_disappear_1h) to 3_600uL,
                            stringResource(R.string.circle_after_1_day) to 86_400uL, stringResource(R.string.circle_after_1_week) to 604_800uL,
                        ).forEach { (label, secs) ->
                            DropdownMenuItem(text = { Text(label) }, onClick = { disappearSecs = secs; showDisappearMenu = false })
                        }
                    }
                }
            }
            // One-time tip (only in 2+ circles, after a few posts): the long-press exists.
            val hintTick by com.blaineam.haven.core.MultiCircleHint.version
            if (hintTick >= 0 && com.blaineam.haven.core.MultiCircleHint.shouldShow(postTargets.size)) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text(stringResource(R.string.composer_circles_hint), color = HavenTheme.textSecondary,
                        fontSize = 12.sp, modifier = Modifier.weight(1f))
                    Text(stringResource(R.string.composer_circles_hint_dismiss), color = HavenTheme.pink,
                        fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.clip(RoundedCornerShape(8.dp))
                            .clickable { com.blaineam.haven.core.MultiCircleHint.markShown() }
                            .padding(horizontal = 10.dp, vertical = 6.dp))
                }
            }
            // Say out loud who this reaches (placeholder naming the circle, labeled Post) — see
            // AudienceComposerBar. Post goes straight out; nothing asks.
            AudienceComposerBar(
                circleName = audienceName,
                draft = draft, onDraftChange = { draft = it },
                circleId = active,
                onImage = rememberImageStager(active) { pendingMedia.add(it) },
                canPost = draft.isNotBlank() || pendingMedia.isNotEmpty() || pendingMusic != null,
                onPost = { postNow() },
                // Only offered when there is somewhere else to post; a single-circle user gets exactly
                // the old behaviour.
                onPostLongClick = if (postTargets.size >= 2) ({ showCirclesSheet = true }) else null,
            )
            }
            }
        }

    }

    KlipySearchEntry(showPostGif, active, onRef = { pendingMedia.add(it) }, onDismiss = { showPostGif = false })
    if (showCirclesSheet) {
        PostToCirclesSheet(
            targets = postTargets, activeId = active,
            onDismiss = { showCirclesSheet = false },
            onPost = { ids -> showCirclesSheet = false; postToCircles(ids) },
        )
    }

    // Full-screen overlays (a borderless Dialog draws above the tab bar — true full-screen).
    viewingStory?.let { start ->
        FullScreenOverlay(onDismiss = { viewingStory = null }) {
            StoryViewer(groups = storyGroups, startGroup = start, onClose = { viewingStory = null })
        }
    }
    if (showStoryCamera) {
        FullScreenOverlay(onDismiss = { showStoryCamera = false }) {
            StoryCameraScreen(onClose = { showStoryCamera = false })
        }
    }
    if (showPostCamera) {
        // In-app camera for a POST: a capture is attached to the composer (stored under the active
        // circle's key) — no story editor.
        FullScreenOverlay(onDismiss = { showPostCamera = false }) {
            StoryCameraScreen(
                onClose = { showPostCamera = false },
                storeCircle = active,
                onCaptured = { ref, _ -> pendingMedia.add(ref); showPostCamera = false },
            )
        }
    }
    if (showMusicDialog) {
        FullScreenOverlay(onDismiss = { showMusicDialog = false }) {
            MusicSearchSheet(
                onPick = { track -> pendingMusic = track; showMusicDialog = false },
                onDismiss = { showMusicDialog = false },
            )
        }
    }
    if (showSchedule) {
        fun doSchedule(sendAtMs: Long) {
            com.blaineam.haven.core.ScheduledStore.schedule(active, draft.trim(), pendingMedia.toList(), disappearSecs, sendAtMs)
            draft = ""; pendingMedia.clear(); pendingMusic = null; disappearSecs = null; showSchedule = false
        }
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { showSchedule = false }, containerColor = HavenTheme.card,
            title = { Text(stringResource(R.string.circle_send_later_title), color = HavenTheme.textPrimary) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(stringResource(R.string.circle_send_later_description),
                        color = HavenTheme.textSecondary, fontSize = 12.sp)
                    val now = java.util.Calendar.getInstance()
                    fun at(addDays: Int, hour: Int): Long = (java.util.Calendar.getInstance().apply {
                        add(java.util.Calendar.DAY_OF_YEAR, addDays); set(java.util.Calendar.HOUR_OF_DAY, hour)
                        set(java.util.Calendar.MINUTE, 0); set(java.util.Calendar.SECOND, 0)
                    }).timeInMillis
                    val eveningToday = at(0, 19)
                    listOfNotNull(
                        stringResource(R.string.circle_send_in_1_hour) to (now.timeInMillis + 3_600_000L),
                        if (eveningToday > now.timeInMillis) stringResource(R.string.circle_send_this_evening) to eveningToday else null,
                        stringResource(R.string.circle_send_tomorrow_morning) to at(1, 9),
                    ).forEach { (label, ms) ->
                        Text(label, color = HavenTheme.pink, fontSize = 15.sp,
                            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable { doSchedule(ms) }.padding(vertical = 10.dp))
                    }
                    Text(stringResource(R.string.circle_pick_date_time), color = HavenTheme.textPrimary, fontSize = 15.sp,
                        modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable {
                            val c = java.util.Calendar.getInstance()
                            android.app.DatePickerDialog(context, { _, y, mo, d ->
                                android.app.TimePickerDialog(context, { _, h, mi ->
                                    val cal = java.util.Calendar.getInstance().apply { set(y, mo, d, h, mi, 0) }
                                    if (cal.timeInMillis > System.currentTimeMillis()) doSchedule(cal.timeInMillis)
                                }, c.get(java.util.Calendar.HOUR_OF_DAY), c.get(java.util.Calendar.MINUTE), false).show()
                            }, c.get(java.util.Calendar.YEAR), c.get(java.util.Calendar.MONTH), c.get(java.util.Calendar.DAY_OF_MONTH))
                                .apply { datePicker.minDate = System.currentTimeMillis() }.show()
                        }.padding(vertical = 10.dp))
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { showSchedule = false }) { Text(stringResource(R.string.common_cancel), color = HavenTheme.textSecondary) } },
        )
    }
}

/** Circle roster + settings (iOS parity): rename, see members, remove/block a member, leave. */
@Composable
private fun CircleManageSheet(circleId: String, onDismiss: () -> Unit) {
    val circlesVersion by HavenNet.circlesVersion
    val version by HavenNet.feedVersion
    // The REAL name — this field renames the circle for everyone, so it must never be seeded with my
    // private nickname (which would silently push my name for it onto the whole circle on Done).
    var name by remember { mutableStateOf(HavenNet.realCircleName(circleId)) }
    // On main that is the cached list (see HavenNet.circlesSnapshot) — re-read it live off main and
    // reseed, unless the user already started typing, so a stale cache can never be renamed back.
    LaunchedEffect(circleId) {
        val seeded = name
        val live = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) { HavenNet.realCircleName(circleId) }
        if (name == seeded) name = live
    }
    var nick by remember { mutableStateOf(com.blaineam.haven.core.CircleSettings.nickname(circleId) ?: "") }
    // Member resolution reads the engine — off main.
    val membersRead = rememberOffMain(Triple(circlesVersion, version, circleId), emptyList<com.blaineam.haven.core.Contact>()) { (_, _, c) ->
        HavenNet.membersOf(c)
    }
    val membersLoaded = membersRead.first?.third == circleId
    val members = if (membersLoaded) membersRead.second else emptyList()
    val isDefault = circleId == com.blaineam.haven.core.DEFAULT_CIRCLE
    val cs = com.blaineam.haven.core.CircleSettings
    val csVersion by cs.version
    androidx.compose.material3.AlertDialog(
        onDismissRequest = onDismiss, containerColor = HavenTheme.card,
        title = { Text(stringResource(R.string.circle_settings_title), color = HavenTheme.textPrimary) },
        text = {
            // SCROLLABLE. An AlertDialog caps its own height, and this sheet carries a rename field,
            // a private nickname, retention, the biometric lock and the member list — more than fits
            // on a small phone. Without a scroll modifier the overflow is simply unreachable: the
            // content is laid out past the bottom of the dialog and nothing can bring it into view,
            // so on a 5.5" screen the lower half of circle settings did not exist.
            Column(
                Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                if (!isDefault) {
                    OutlinedTextField(
                        value = name, onValueChange = { name = it }, singleLine = true,
                        label = { Text(stringResource(R.string.circle_circle_name_label)) }, modifier = Modifier.fillMaxWidth(),
                        colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink),
                    )
                    Text(stringResource(R.string.circle_name_description),
                        color = HavenTheme.textSecondary, fontSize = 11.sp)
                }
                // A PRIVATE name, alongside the shared rename above. Renaming a circle already
                // renamed it for everyone in it, which is not the same thing as wanting your own name
                // for it — this is the contact-nickname shape: local, never sent, never synced.
                OutlinedTextField(
                    value = nick, onValueChange = { nick = it }, singleLine = true,
                    label = { Text(stringResource(R.string.circle_your_name_label)) }, modifier = Modifier.fillMaxWidth(),
                    colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink),
                )
                Text(stringResource(R.string.circle_your_name_description),
                    color = HavenTheme.textSecondary, fontSize = 11.sp)
                // Per-circle media overrides (parity with iOS "Media in this circle"). Each falls
                // back to the app-wide default in Settings unless pinned here.
                key(csVersion) {
                    Text(stringResource(R.string.circle_media_section_title), color = HavenTheme.textSecondary, fontSize = 12.sp)
                    OverrideRow(stringResource(R.string.circle_save_own_posts), cs.saveOwnOverride(circleId)) { cs.setSaveOwn(circleId, it) }
                    OverrideRow(stringResource(R.string.circle_save_others_posts), cs.saveOthersOverride(circleId)) { cs.setSaveOthers(circleId, it) }
                    OverrideRow(stringResource(R.string.circle_auto_optimize_media), cs.optimizeOverride(circleId)) { cs.setOptimize(circleId, it) }
                    RetentionOverrideRow(cs.retentionOverride(circleId)) { cs.setRetention(circleId, it) }
                    Text(stringResource(R.string.circle_media_override_description),
                        color = HavenTheme.textSecondary, fontSize = 11.sp)
                }
                // Per-circle relay OVERRIDE: pick which CONFIGURED relays this circle uses. Adding /
                // removing relays lives under Settings ▸ Relays — not here.
                CircleRelaySection(circleId)
                Text(stringResource(R.string.circle_members_count, members.size), color = HavenTheme.textSecondary, fontSize = 12.sp)
                if (members.isEmpty() && membersLoaded) {
                    Text(stringResource(R.string.circle_no_members), color = HavenTheme.textSecondary, fontSize = 13.sp)
                }
                members.forEach { m ->
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        HavenAvatar(m.idHex, m.name, size = 30.dp)
                        Spacer(Modifier.size(8.dp))
                        Text(m.name, color = HavenTheme.textPrimary, modifier = Modifier.weight(1f), maxLines = 1)
                        // Private, one-to-one — the way to write to just this person instead of the
                        // whole circle. Only for people I hold as contacts (a DM needs their keys).
                        val asContact = HavenNet.contacts.firstOrNull { it.idHex.equals(m.idHex, true) }
                        if (asContact != null && !m.idHex.equals(HavenNet.nodeIdHex, true)) {
                            val cd = stringResource(R.string.circle_member_message_cd, m.name)
                            Box(Modifier.size(34.dp).clip(CircleShape).clickable {
                                ComposerAudience.openThread(HavenNet.startDm(asContact))
                                onDismiss()
                            }.semantics { contentDescription = cd }, contentAlignment = Alignment.Center) {
                                Icon(Icons.AutoMirrored.Filled.Chat, null, tint = HavenTheme.pink, modifier = Modifier.size(18.dp))
                            }
                        }
                        Text(stringResource(R.string.common_remove), color = HavenTheme.pink, fontSize = 13.sp,
                            modifier = Modifier.clickable { HavenNet.removeFromCircle(circleId, m.idHex) }.padding(horizontal = 6.dp, vertical = 4.dp))
                        Text(stringResource(R.string.circle_block), color = Color(0xFFEF4444), fontSize = 13.sp,
                            modifier = Modifier.clickable { HavenNet.block(m.idHex) }.padding(horizontal = 6.dp, vertical = 4.dp))
                    }
                }
            }
        },
        confirmButton = {
            androidx.compose.material3.TextButton(onClick = {
                if (!isDefault && name.isNotBlank()) HavenNet.renameCircle(circleId, name.trim())
                com.blaineam.haven.core.CircleSettings.setNickname(circleId, nick)   // blank clears it
                onDismiss()
            }) { Text(stringResource(R.string.common_done), color = HavenTheme.pink) }
        },
        dismissButton = {
            if (!isDefault) androidx.compose.material3.TextButton(onClick = { HavenNet.leaveCircle(circleId); onDismiss() }) {
                Text(stringResource(R.string.circle_leave_circle), color = Color(0xFFEF4444))
            }
        },
    )
}

/** Tri-state per-circle override: Auto (inherit global) / On / Off. */
@Composable
private fun OverrideRow(label: String, current: Boolean?, onSet: (Boolean?) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, color = HavenTheme.textPrimary, fontSize = 13.sp, modifier = Modifier.weight(1f), maxLines = 1)
        OverrideSeg(stringResource(R.string.circle_toggle_auto), current == null) { onSet(null) }
        OverrideSeg(stringResource(R.string.circle_toggle_on), current == true) { onSet(true) }
        OverrideSeg(stringResource(R.string.circle_toggle_off), current == false) { onSet(false) }
    }
}

@Composable
private fun OverrideSeg(text: String, selected: Boolean, onClick: () -> Unit) {
    Text(
        text,
        color = if (selected) HavenTheme.textPrimary else HavenTheme.textSecondary,
        fontSize = 12.sp, fontWeight = if (selected) FontWeight.Bold else FontWeight.Normal,
        modifier = Modifier.clip(RoundedCornerShape(6.dp))
            .background(if (selected) HavenTheme.pink.copy(alpha = 0.28f) else Color.Transparent)
            .clickable { onClick() }.padding(horizontal = 8.dp, vertical = 4.dp),
    )
}

/**
 * Per-circle relay OVERRIDE: toggle which of your CONFIGURED relays this circle uses. Adding /
 * removing / configuring relays lives under Settings ▸ Relays — this only SELECTS among the ones you
 * already configured. The all-circles default always applies (shown but locked). Parity with iOS
 * `CircleRelayOverrideSection`, wired to HavenNet's per-circle relay associations.
 */
@Composable
private fun CircleRelaySection(circleId: String) {
    val relaysVersion by HavenNet.relaysVersion
    val configured = remember(relaysVersion) { HavenNet.allRelayEntries().filter { it.active } }
    val explicit = remember(relaysVersion, circleId) { HavenNet.explicitRelaysForCircle(circleId).toSet() }
    val default = remember(relaysVersion) { HavenNet.defaultRelay() }

    Text(stringResource(R.string.circle_relays_section_title), color = HavenTheme.textSecondary, fontSize = 12.sp)
    if (configured.isEmpty()) {
        Text(stringResource(R.string.circle_relays_empty),
            color = HavenTheme.textSecondary, fontSize = 11.sp)
        return
    }
    configured.forEach { e ->
        val isDefault = default == e.hex
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(e.name, color = HavenTheme.textPrimary, fontSize = 13.sp, maxLines = 1)
                if (isDefault) Text(stringResource(R.string.circle_relay_default_label), color = HavenTheme.textSecondary, fontSize = 10.sp)
            }
            androidx.compose.material3.Switch(
                checked = explicit.contains(e.hex) || isDefault,
                enabled = !isDefault,   // the default is always on; manage it under Settings ▸ Relays
                onCheckedChange = { on -> HavenNet.setCircleRelay(circleId, e.hex, on) },
                colors = androidx.compose.material3.SwitchDefaults.colors(
                    checkedThumbColor = Color.White, checkedTrackColor = HavenTheme.pink),
            )
        }
    }
    Text(stringResource(R.string.circle_relays_footer),
        color = HavenTheme.textSecondary, fontSize = 11.sp)
}

/** Per-circle auto-delete override: Auto (inherit) / Keep forever / 1d / 1w / 30d / 1yr. */
@Composable
private fun RetentionOverrideRow(currentDays: Int?, onSet: (Int?) -> Unit) {
    var open by remember { mutableStateOf(false) }
    val label = when (currentDays) {
        null -> stringResource(R.string.circle_toggle_auto); 0 -> stringResource(R.string.circle_keep_forever)
        1 -> stringResource(R.string.circle_after_1_day); 7 -> stringResource(R.string.circle_after_1_week)
        30 -> stringResource(R.string.circle_after_30_days); 365 -> stringResource(R.string.circle_after_1_year)
        else -> stringResource(R.string.circle_after_n_days, currentDays)
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.circle_auto_delete_posts), color = HavenTheme.textPrimary, fontSize = 13.sp, modifier = Modifier.weight(1f), maxLines = 1)
        Box {
            Text(label, color = HavenTheme.pink, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clip(RoundedCornerShape(6.dp)).clickable { open = true }.padding(horizontal = 8.dp, vertical = 4.dp))
            DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                val opts = listOf<Pair<String, Int?>>(
                    stringResource(R.string.circle_auto_use_default) to null, stringResource(R.string.circle_keep_forever) to 0,
                    stringResource(R.string.circle_after_1_day) to 1, stringResource(R.string.circle_after_1_week) to 7,
                    stringResource(R.string.circle_after_30_days) to 30, stringResource(R.string.circle_after_1_year) to 365,
                )
                opts.forEach { (t, v) ->
                    DropdownMenuItem(text = { Text(t) }, onClick = { onSet(v); open = false })
                }
            }
        }
    }
}

/** Short label for a disappearing-post window (mirrors the composer chip). */
private fun disappearLabel(secs: ULong, context: android.content.Context): String = when (secs) {
    3_600uL -> context.getString(R.string.circle_time_hours, 1)
    86_400uL -> context.getString(R.string.circle_time_days, 1)
    604_800uL -> context.getString(R.string.circle_time_weeks, 1)
    else -> context.getString(R.string.circle_time_hours, (secs / 3_600uL).toInt())
}

/** Hosts content in a borderless full-screen dialog window so it covers the bottom tab bar too.
 *
 *  A Dialog window routes the system back gesture to [onDismiss] itself, so everything hosted here
 *  (settings, the story viewer, the media viewer, the camera, the people list…) gets Android's back
 *  behaviour for free — back closes the cover and returns you to what was underneath it. */
@Composable
fun FullScreenOverlay(onDismiss: () -> Unit, secure: Boolean = false, content: @Composable () -> Unit) {
    androidx.compose.ui.window.Dialog(
        onDismissRequest = onDismiss,
        properties = androidx.compose.ui.window.DialogProperties(
            usePlatformDefaultWidth = false, dismissOnClickOutside = false,
            // decorFitsSystemWindows=false or this Dialog reports EVERY window inset as 0 —
            // measured live: navBottom=0 imeBottom=0 statusTop=0. That makes navigationBarsPadding()
            // and imePadding() SILENT NO-OPS for anything inside, which is why the story viewer's
            // reply row sat under the gesture pill and could never lift above the keyboard. Content
            // here already asks for the insets it wants; this is what lets those requests be heard.
            decorFitsSystemWindows = false,
            securePolicy = if (secure) androidx.compose.ui.window.SecureFlagPolicy.SecureOn
                else androidx.compose.ui.window.SecureFlagPolicy.Inherit,
        ),
    ) {
        // Anything hosted here COVERS the feed (viewer, story camera, story player). A post's song was
        // left playing underneath, competing with whatever the cover puts on screen — a video's own
        // audio, a story's track, a viewfinder. Stop it on the way in; the cover owns the audio now.
        androidx.compose.runtime.DisposableEffect(Unit) {
            MusicPlayer.stop()
            onDispose { }
        }
        Box(Modifier.fillMaxSize().background(HavenTheme.background)) { content() }
    }
}

@Composable
private fun PendingCard(req: PendingRequest) {
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)
            .havenCard().padding(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(stringResource(R.string.circle_wants_to_connect, req.name), color = HavenTheme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Text(stringResource(R.string.circle_safety_phrase, com.blaineam.haven.core.SafetyWords.phrase(req.verifyHex)),
                color = HavenTheme.textSecondary, fontSize = 11.sp)
        }
        Text(stringResource(R.string.circle_accept), color = HavenTheme.pink, fontWeight = FontWeight.SemiBold,
            modifier = Modifier.clip(RoundedCornerShape(8.dp)).clickable { HavenNet.approve(req) }.padding(8.dp))
        Text(stringResource(R.string.circle_ignore), color = HavenTheme.textSecondary,
            modifier = Modifier.clip(RoundedCornerShape(8.dp)).clickable { HavenNet.dismiss(req) }.padding(8.dp))
    }
}

/** The marker an owned circle's id carries. Kept next to the UI that reasons about it; the core mints
 *  and verifies these ids — nothing here should ever try to construct one. */
private const val OWNED_CIRCLE_PREFIX = "c1"

/**
 * Carrying an older circle onto one with a verified owner.
 *
 * Circles made before 1.0.7 have no owner — nothing recorded who created them, because until the
 * group became shared it never mattered. Without an owner there's nobody a circle can check a removal
 * against, so those circles keep the encryption they already have rather than moving to the newer
 * group layer.
 *
 * The way across is an offer: whoever made the circle offers a replacement whose id is tied to them,
 * and each member decides whether to follow it. That decision is deliberately a person's, not the
 * app's: the offer is signed, and we can prove it really came from whoever signed it and that the
 * replacement is genuinely theirs — but nothing can prove they made the ORIGINAL circle, since it
 * never had an owner to record. So we show who is asking and let the user choose. If two people both
 * claim it, both are shown; the app picks neither.
 */
@Composable
private fun CircleUpgradeBanner(circleId: String) {
    // Following an offer stands up a new circle (circles); an offer ARRIVING is inbound traffic (feed).
    val circlesV by HavenNet.circlesVersion
    val feedV by HavenNet.feedVersion
    // Both reads go through the engine and re-run on every feed bump — off main.
    val upgradeRead = rememberOffMain(Triple(circleId, circlesV, feedV), emptyList<CircleUpgradeOffer>() to false) { (c, _, _) ->
        HavenNet.pendingCircleUpgrades(c) to HavenNet.circleIsUpgradable(c)
    }
    val upgradeState = if (upgradeRead.first?.first == circleId) upgradeRead.second else emptyList<CircleUpgradeOffer>() to false
    val offers = upgradeState.first
    // Offers from OTHER people — mine need no confirmation (I made the offer).
    val theirs = offers.filter { !it.mine }

    if (theirs.isNotEmpty()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { theirs.forEach { FollowUpgradeCard(circleId, it) } }
        return
    }
    // Can I offer to upgrade this one? Any legacy circle with no verified owner yet — shown to every
    // member (no device records who made a pre-1.0.7 circle), and the core refuses to author one on a
    // circle that already names its creator. (Previously this required a per-device created-circles
    // record that legacy circles never had, so the offer never appeared at all.)
    val iCanOffer = upgradeState.second && offers.none { it.mine }
    if (iCanOffer) OfferUpgradeCard(circleId)
}

/** Someone is asking us to follow their replacement. Named, never auto-accepted. */
@Composable
private fun FollowUpgradeCard(circleId: String, offer: CircleUpgradeOffer) {
    // Everything in this banner is white-on-brand-gradient — never themed.
    Row(
        Modifier.fillMaxWidth()
            .background(HavenTheme.brandHorizontal, RoundedCornerShape(16.dp))
            .padding(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Filled.VerifiedUser, contentDescription = null, tint = Color.White, modifier = Modifier.size(24.dp))
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(stringResource(R.string.circle_upgrading_format, HavenNet.displayName(offer.fromHex), offer.name),
                color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(2.dp))
            // Say plainly what we can and can't vouch for — the user is the one deciding.
            Text(
                stringResource(R.string.circle_follow_disclaimer),
                color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp,
            )
        }
        Spacer(Modifier.width(8.dp))
        UpgradeAction(stringResource(R.string.circle_follow_action)) { HavenNet.followCircleUpgrade(circleId, offer.newCircleId) }
    }
}

/** I made this circle — offer its replacement. */
@Composable
private fun OfferUpgradeCard(circleId: String) {
    Row(
        Modifier.fillMaxWidth()
            .background(HavenTheme.brandHorizontal, RoundedCornerShape(16.dp))
            .padding(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Filled.Lock, contentDescription = null, tint = Color.White, modifier = Modifier.size(24.dp))
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(stringResource(R.string.circle_upgrade_this_circle_title), color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(2.dp))
            Text(
                stringResource(R.string.circle_upgrade_this_circle_description),
                color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp,
            )
        }
        Spacer(Modifier.width(8.dp))
        UpgradeAction(stringResource(R.string.circle_upgrade_action)) { HavenNet.offerCircleUpgrade(circleId) }
    }
}

/** The banner's action pill — solid white on the gradient, so it reads as the prominent action. */
@Composable
private fun UpgradeAction(text: String, onClick: () -> Unit) {
    Text(
        text,
        color = HavenTheme.accent1, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
        modifier = Modifier.clip(RoundedCornerShape(50)).background(Color.White)
            .clickable { onClick() }.padding(horizontal = 14.dp, vertical = 8.dp),
    )
}

/**
 * Decode a stored (sealed) media id into an Image thumbnail, off the main thread. IMAGES are decoded
 * DOWNSAMPLED; VIDEOS get a poster frame via MediaMetadataRetriever (never decoded as an image — that
 * both fails and reads the whole file into RAM, which OOM-crashed the feed on low-heap phones when a
 * large synced video rendered). Media too big to decrypt on this device yields no bitmap: we show a
 * plain tile (a video overlays its play glyph) instead of an endless spinner.
 */
/**
 * The preview tile for one STAGED attachment, shared by the post composer and the DM composer.
 *
 * It draws something for every attachment, unconditionally: the poster/photo when there is one, a
 * labelled glyph when there isn't — a video whose poster frame hasn't been cut yet, a zip, a voice
 * note. An attachment you can't see is an attachment you don't trust, and "nothing in the tray" is
 * indistinguishable from "the attach silently failed". Apple parity (`ComposerAttachmentTile`).
 *
 * Decoding runs on IO, not in composition: `videoPoster` is a MediaMetadataRetriever seek, which is
 * exactly the kind of work that stutters a composer the moment you pick a clip.
 */
@Composable
fun ComposerAttachmentTile(
    circleId: String,
    ref: String,
    size: androidx.compose.ui.unit.Dp = 56.dp,
    onRemove: (() -> Unit)? = null,
) {
    val fv = com.blaineam.haven.core.HavenNet.feedVersion.value
    val bmp by androidx.compose.runtime.produceState<ImageBitmap?>(null, ref, circleId, fv) {
        value = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            // Prefer the declared thumb companion — for a just-encoded video that JPEG is already on
            // disk, while the poster seek may be slow or may not resolve a frame at all.
            val companion = com.blaineam.haven.core.HavenNet.thumbRefFor(ref)
                ?.takeIf { LocalMedia.has(it) }
                ?.let { LocalMedia.displayBitmap(circleId, it, 256, 256, com.blaineam.haven.core.BitmapSizing.Fit.CROP, cap = 256) }
            val raw = companion
                ?: LocalMedia.displayBitmap(circleId, ref, 256, 256, com.blaineam.haven.core.BitmapSizing.Fit.CROP, cap = 256)
            raw?.asImageBitmap()
        }
    }
    Box(
        Modifier.size(size).clip(RoundedCornerShape(10.dp)).background(HavenTheme.card),
        contentAlignment = Alignment.Center,
    ) {
        val shot = bmp
        if (shot != null) {
            Image(shot, contentDescription = null, modifier = Modifier.matchParentSize(),
                  contentScale = ContentScale.Crop)
            // White-on-media, so you can tell a clip from a photo at tile size.
            if (LocalMedia.isVideo(ref)) {
                Icon(Icons.Filled.Videocam, null, tint = Color.White, modifier = Modifier.size(20.dp))
            }
        } else {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(
                    when {
                        LocalMedia.isVideo(ref) -> Icons.Filled.Videocam
                        LocalMedia.isAudio(ref) -> Icons.Filled.Mic
                        LocalMedia.isFile(ref) -> Icons.AutoMirrored.Filled.InsertDriveFile
                        else -> Icons.Filled.Photo
                    },
                    null, tint = HavenTheme.textSecondary, modifier = Modifier.size(22.dp),
                )
                Text(
                    when {
                        LocalMedia.isVideo(ref) -> stringResource(R.string.circle_video_label)
                        LocalMedia.isAudio(ref) -> stringResource(R.string.circle_voice_label)
                        LocalMedia.isFile(ref) -> stringResource(R.string.circle_file_label)
                        else -> stringResource(R.string.circle_photo_label)
                    },
                    color = HavenTheme.textSecondary, fontSize = 9.sp,
                )
            }
        }
        if (onRemove != null) {
            // White-on-black-scrim over the media thumb — not a theme surface.
            Text("✕", color = Color.White, fontSize = 13.sp,
                modifier = Modifier.align(Alignment.TopEnd).padding(3.dp).clip(CircleShape)
                    .background(Color.Black.copy(alpha = 0.6f)).clickable { onRemove() }
                    .padding(horizontal = 6.dp, vertical = 1.dp))
        }
    }
}

@Composable
fun MediaImage(circleId: String, id: String, modifier: Modifier = Modifier,
               contentScale: ContentScale = ContentScale.FillWidth,
               // Longest edge to decode to. The default is sized for a phone screen, NOT for the
               // source: a 4032px import decoded at 2048 costs ~17MB of heap per copy, and the
               // story viewer holds several at once. Callers that only need a blurred wash pass
               // something tiny.
               reqDim: Int = 1280) {
    // Decode for the box the tile is actually laid out in (see BitmapSizing): a 44dp chip or a 56dp
    // story ring no longer holds a 1280px bitmap. `reqDim` stays the ceiling.
    val box = remember { mutableStateOf(androidx.compose.ui.unit.IntSize.Zero) }
    val (bmp, done) = rememberMediaBitmap(circleId, id, reqDim = reqDim, box = box.value,
        fit = contentScale.bitmapFit())
    MediaBitmapContent(circleId, id, bmp, done, modifier.reportBox(box), contentScale)
}

/** The decode-sizing rule for a Compose [ContentScale]. */
private fun ContentScale.bitmapFit(): com.blaineam.haven.core.BitmapSizing.Fit = when (this) {
    ContentScale.Crop, ContentScale.FillBounds, ContentScale.FillHeight -> com.blaineam.haven.core.BitmapSizing.Fit.CROP
    ContentScale.FillWidth -> com.blaineam.haven.core.BitmapSizing.Fit.FILL_WIDTH
    else -> com.blaineam.haven.core.BitmapSizing.Fit.FIT
}

/**
 * Publishes the incoming layout constraints' bounded edges (px; 0 = unbounded) into [box] without
 * changing measurement, so the decode can size itself to the tile. Written once — the first real
 * measurement — so a re-layout never restarts a decode that is already in hand.
 */
private fun Modifier.reportBox(box: androidx.compose.runtime.MutableState<androidx.compose.ui.unit.IntSize>): Modifier =
    this.layout { measurable, constraints ->
        if (box.value == androidx.compose.ui.unit.IntSize.Zero) {
            val w = if (constraints.hasBoundedWidth) constraints.maxWidth else 0
            val h = if (constraints.hasBoundedHeight) constraints.maxHeight else 0
            if (w > 0 || h > 0) box.value = androidx.compose.ui.unit.IntSize(w, h)
        }
        val p = measurable.measure(constraints)
        layout(p.width, p.height) { p.place(0, 0) }
    }

/** Decrypt + decode a media ref's bitmap off the main thread, ONCE per (ref, circle) — `load()` is a
 *  full AEAD open of the whole file, so anything that wants these pixels shares this rather than
 *  asking again. Returns the bitmap (null = nothing to show) plus a done flag, so a caller can tell
 *  "still loading" from "there is no bitmap". */
@Composable
private fun rememberMediaBitmap(circleId: String, ref: String, reloadKey: Any? = null,
                                reqDim: Int = 1280,
                                box: androidx.compose.ui.unit.IntSize? = null,
                                fit: com.blaineam.haven.core.BitmapSizing.Fit = com.blaineam.haven.core.BitmapSizing.Fit.FIT,
                                ): Pair<ImageBitmap?, Boolean> {
    var bmp by remember(ref, circleId) { mutableStateOf<ImageBitmap?>(null) }
    var done by remember(ref, circleId) { mutableStateOf(false) }
    // Re-attempt whenever the feed bumps WHILE we still have nothing to show — this is how a tile
    // whose bytes were missing (still syncing, or a just-tapped "Download") flips to the real image
    // once the blob lands, without navigating away. It's cheap: with a bitmap already in hand the
    // guard below skips the decrypt entirely, so an established image never re-decodes on a bump.
    val fv = com.blaineam.haven.core.HavenNet.feedVersion.value
    // `reloadKey` re-asks WITHOUT clearing what's already drawn: a video's poster only becomes
    // readable once the clip has been decrypted to cache, and blinking the page out to go fetch it
    // would be worse than showing it a beat late.
    // A caller that measures its tile (`box` non-null) waits for that first measurement, so the one
    // decode it pays for is already the right size; IntSize.Zero means "not laid out yet".
    val measured = box == null || box != androidx.compose.ui.unit.IntSize.Zero
    LaunchedEffect(ref, circleId, reloadKey, if (bmp == null) fv else 0, measured) {
        if (bmp != null) return@LaunchedEffect   // already have pixels — a feed bump is a no-op here
        if (!measured) return@LaunchedEffect
        val b = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            // Display-only pixels: sized to the tile and hardware-backed (LocalMedia.displayBitmap).
            LocalMedia.displayBitmap(circleId, ref, box?.width ?: 0, box?.height ?: 0, fit, cap = reqDim)
                ?.asImageBitmap()
        }
        if (b != null || !done) bmp = b
        done = true
    }
    return bmp to done
}

/**
 * Which post a media tile belongs to, and who wrote it. Needed to ask the AUTHOR to put a swept blob
 * back (and to deep-link the notification when they do).
 *
 * Ambient rather than a parameter: a tile is six composables deep by the time it discovers its bytes
 * are missing, and the intervening ones (galleries, pagers, thumbnails) have no business knowing
 * about posts. Null wherever a tile ISN'T inside a post — a profile header, a DM attachment — where
 * the ask simply isn't offered rather than guessing at an author.
 */
data class PostMediaContext(val circleId: String, val postId: String, val authorShort: String, val isMe: Boolean)

val LocalPostMediaContext = androidx.compose.runtime.compositionLocalOf<PostMediaContext?> { null }

/** The states of a media bitmap: the image, a graceful missing-media placeholder (bytes absent), a
 *  plain tile (bytes present but undrawable — e.g. an un-played video's missing poster), or a spinner. */
@Composable
private fun MediaBitmapContent(circleId: String, ref: String, bmp: ImageBitmap?, done: Boolean,
                               modifier: Modifier, contentScale: ContentScale) {
    // Observe the evicted-store version so this recomposes when a "Download" tap clears an eviction.
    com.blaineam.haven.core.EvictedMediaStore.version.value
    val hasBytes = remember(ref, com.blaineam.haven.core.HavenNet.feedVersion.value) { LocalMedia.has(ref) }
    when {
        // The full-res pixels are here. Cross-dissolve them OVER the tiny `thumb:` companion rather
        // than cutting the branch: the thumb IS the same picture, only smaller, so fading between them
        // is the entire progressive-loading story — the media just gets clearer where it sits, with no
        // flicker and no status line to explain it. Apple parity (`FeedImage`).
        //
        // The photo is the sizing child; the placeholder underneath uses `matchParentSize()`, which
        // contributes nothing to layout — so a `fillMaxWidth()` + `FillWidth` tile still takes its
        // height from the photo's aspect ratio exactly as it did before.
        bmp != null -> {
            // Cheap: a map lookup plus a file-exists, no decode. With no thumb held there is nothing
            // to fade FROM, and animating in from a grey card is a worse first frame than just
            // drawing the photo — so those tiles skip the fade entirely.
            val hasThumb = remember(ref) {
                com.blaineam.haven.core.HavenNet.thumbRefFor(ref)?.let { LocalMedia.has(it) } == true
            }
            var shown by remember(ref) { mutableStateOf(false) }
            val alpha by androidx.compose.animation.core.animateFloatAsState(
                targetValue = if (shown || !hasThumb) 1f else 0f,
                animationSpec = androidx.compose.animation.core.tween(220),
                label = "mediaCrossfade",
            )
            Box {
                // Mounted only for the length of the dissolve, so an established photo never pays for
                // the thumb decode. `bytesPresent` is true by definition here, so the placeholder
                // draws the thumb and nothing else — no spinner, no caption.
                if (alpha < 1f) {
                    MissingMediaPlaceholder(circleId, ref, LocalMedia.isVideo(ref), Modifier.matchParentSize())
                }
                Image(bmp, contentDescription = stringResource(R.string.circle_photo_label),
                      modifier = modifier.graphicsLayer { this.alpha = alpha },
                      contentScale = contentScale)
                // A GIF / animated WebP / APNG: the poster above is its first frame; this layer plays
                // it for a few seconds when it is on screen, then rests (shared AnimationHost policy).
                if (com.blaineam.haven.core.AnimatedRefs.isAnimated(ref)) {
                    AnimatedMediaOverlay(circleId, ref, contentScale, Modifier.matchParentSize())
                }
            }
            LaunchedEffect(ref) { shown = true }
        }
        // Finished loading with no bitmap AND the bytes aren't on disk → the graceful placeholder
        // (a "Download N" affordance for a deliberately-evicted blob, a spinner while it's fetching,
        // or "No longer available"), NOT a perpetual blank spinner.
        done && !hasBytes -> MissingMediaPlaceholder(circleId, ref, LocalMedia.isVideo(ref), modifier, whole = contentScale == ContentScale.Fit)
        // Finished with bytes present but no bitmap (video with no poster yet, or too big to decode
        // here) → a plain tile. MediaThumb/MediaPage overlay the play glyph for videos.
        done -> Box(modifier.background(HavenTheme.card))
        else -> Box(modifier.background(HavenTheme.card), contentAlignment = Alignment.Center) {
            androidx.compose.material3.CircularProgressIndicator(
                color = HavenTheme.pink, strokeWidth = 2.dp, modifier = Modifier.size(22.dp))
        }
    }
}

/** A graceful placeholder for a referenced blob whose bytes aren't on disk. Honest states,
 *  mirroring iOS `MissingMediaPlaceholder`:
 *   • deliberately evicted ("Manage media" / limit sweep) → a "Download N" affordance (re-fetches on tap);
 *   • actively downloading → a spinner, with chunk progress (i/n) for large chunked blobs;
 *   • relays reachable but empty → "Waiting for sender…" (their device hasn't uploaded it yet);
 *   • relay/peers no longer have it → "No longer available" + Retry (+ Ask for it back);
 *   • simply still syncing (never evicted) → the plain "still loading" spinner, but ONLY when there
 *     is no thumb to show; with a thumb held the tile is just the picture, waiting to get sharper.
 *  Rendered over the post's `thumb:` companion when its tiny bytes are held, so the card has real
 *  shape + color instead of a grey box. */
@Composable
private fun MissingMediaPlaceholder(circleId: String, ref: String, isVideo: Boolean, modifier: Modifier, whole: Boolean = false) {
    val context = LocalContext.current
    // Observe live download state + the evicted-store version so the tile reacts to taps/timeouts.
    com.blaineam.haven.core.EvictedMediaStore.version.value
    val downloading = com.blaineam.haven.core.HavenNet.downloadingMedia.contains(ref)
    // The bytes are actually on disk. Trust the filesystem over the in-flight bookkeeping: a
    // `downloadingMedia` entry left behind (a path that returns without clearing it, a restore that
    // lands via a different route than the one that set the flag) would otherwise park a spinner on
    // top of media that finished — reported from the field as "media obviously downloaded and
    // blurred, with a loading status hanging over it". Apple parity (MissingMediaPlaceholder).
    val bytesPresent = LocalMedia.has(ref)
    // On screen without its bytes → fetch it (older posts are never prefetched full-size).
    LaunchedEffect(circleId, ref, bytesPresent) {
        if (!bytesPresent) com.blaineam.haven.core.HavenNet.requestMediaOnView(circleId, ref)
    }
    val unavailable = com.blaineam.haven.core.HavenNet.unavailableMedia.contains(ref)
    val waiting = com.blaineam.haven.core.HavenNet.waitingForSenderMedia.contains(ref)
    val findingRelay = com.blaineam.haven.core.HavenNet.findingRelayMedia.contains(ref)
    val progress = com.blaineam.haven.core.HavenNet.mediaRestoreProgress[ref]
    val evictedBytes = com.blaineam.haven.core.EvictedMediaStore.size(ref)
    // The post's blurred tiny thumb companion, when declared AND its ≤32KB bytes have arrived —
    // prefetched unconditionally, so the loading card usually looks like the photo.
    val fv = com.blaineam.haven.core.HavenNet.feedVersion.value
    val thumbBmp = remember(ref, fv) {
        com.blaineam.haven.core.HavenNet.stillRefFor(ref)
            ?.takeIf { LocalMedia.has(it) }
            ?.let { LocalMedia.imageBitmap(circleId, it, reqDim = 512)?.asImageBitmap() }
    }
    Box(modifier.background(HavenTheme.card), contentAlignment = Alignment.Center) {
        if (thumbBmp != null) {
            // SHARP, and with nothing over it. The thumb IS the picture, just smaller — blurring it
            // and dropping a scrim + a status line on top made a post that was loading fine look
            // broken. It sits here until the full-res bytes arrive. Apple parity.
            // On a page of a post it is shown whole over its own blur, as the full one will be (`whole`).
            if (whole) MediaBackdrop(thumbBmp, Modifier.matchParentSize())
            Image(thumbBmp, contentDescription = null,
                modifier = Modifier.matchParentSize(),
                contentScale = if (whole) ContentScale.Fit else ContentScale.Crop)
        }
        when {
            // Present but the parent still had us on screen — show the blurred thumb with NO chrome;
            // the real tile swaps in on the next recomposition. No spinner over finished media.
            bytesPresent -> Unit
            // We are holding a picture of it and it is on its way: show the picture. A spinner and a
            // "Waiting for sender…" caption over a photo that is visibly there reads as an error, and
            // it is not one — nothing here needs the user to do anything.
            thumbBmp != null && (downloading || waiting) && !unavailable -> Unit
            downloading -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                androidx.compose.material3.CircularProgressIndicator(
                    color = HavenTheme.pink, strokeWidth = 2.dp, modifier = Modifier.size(22.dp))
                Spacer(Modifier.height(8.dp))
                // Honest i/n while a big chunked blob reassembles (resumable across retries).
                Text(
                    if (progress != null && progress.second > 1) stringResource(R.string.circle_downloading_progress, progress.first, progress.second)
                    else stringResource(R.string.circle_downloading),
                    color = if (thumbBmp != null) Color.White else HavenTheme.textSecondary, fontSize = 12.sp,
                )
            }
            // This device knows no relay for the circle yet, so nothing was asked and nothing is "missing":
            // say what is really happening instead of blaming the sender.
            findingRelay && !waiting && !unavailable -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                androidx.compose.material3.CircularProgressIndicator(
                    color = HavenTheme.pink, strokeWidth = 2.dp, modifier = Modifier.size(22.dp))
                Spacer(Modifier.height(8.dp))
                Text(stringResource(R.string.circle_finding_relay),
                    color = HavenTheme.textSecondary, fontSize = 12.sp)
            }
            waiting && !unavailable -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                // The relays answered and none holds it — the SENDER hasn't uploaded it yet. A
                // different truth from "downloading" (we aren't) and "gone" (it never arrived).
                Icon(Icons.Filled.HourglassEmpty, null,
                    tint = if (thumbBmp != null) Color.White else HavenTheme.textSecondary,
                    modifier = Modifier.size(28.dp))
                Spacer(Modifier.height(6.dp))
                Text(stringResource(R.string.circle_waiting_for_sender),
                    color = if (thumbBmp != null) Color.White else HavenTheme.textSecondary, fontSize = 12.sp)
            }
            unavailable -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Filled.WifiOff, null, tint = HavenTheme.textSecondary, modifier = Modifier.size(28.dp))
                Spacer(Modifier.height(6.dp))
                Text(stringResource(R.string.circle_no_longer_available), color = HavenTheme.textSecondary, fontSize = 12.sp)
                Spacer(Modifier.height(6.dp))
                Text(stringResource(R.string.common_retry), color = HavenTheme.pink, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.clip(RoundedCornerShape(8.dp))
                        .clickable { com.blaineam.haven.core.HavenNet.downloadEvicted(ref) }
                        .padding(horizontal = 10.dp, vertical = 4.dp))
                // A relay's retention swept this, but the AUTHOR probably still has the original.
                // Asking them is the difference between "gone" and "gone from the relay".
                com.blaineam.haven.core.MediaWantedStore.version.intValue
                val post = LocalPostMediaContext.current
                when {
                    // isManuallyWanted: the automatic sweep marks refs wanted too, and promising
                    // "we'll tell you" for one of those is a notification that never comes — and it
                    // hides the button that would earn one.
                    com.blaineam.haven.core.MediaWantedStore.isManuallyWanted(ref) -> {
                        Spacer(Modifier.height(6.dp))
                        Text(stringResource(R.string.circle_will_tell_you), color = HavenTheme.textSecondary, fontSize = 11.sp)
                    }
                    // Nothing to ask for on your own post: you ARE the author, so if the bytes are
                    // gone here they're gone everywhere.
                    post != null && !post.isMe -> {
                        Spacer(Modifier.height(6.dp))
                        Text(stringResource(R.string.circle_ask_for_it_back), color = HavenTheme.pink, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.clip(RoundedCornerShape(8.dp))
                                .clickable {
                                    com.blaineam.haven.core.HavenNet.requestMediaWhenAvailable(
                                        ref, post.circleId, post.postId, post.authorShort, manual = true)
                                }
                                .padding(horizontal = 10.dp, vertical = 4.dp))
                    }
                }
            }
            evictedBytes != null -> Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier.clip(RoundedCornerShape(12.dp))
                    .clickable { com.blaineam.haven.core.HavenNet.downloadEvicted(ref) }
                    .padding(12.dp),
            ) {
                Icon(Icons.Filled.Download, null, tint = HavenTheme.pink, modifier = Modifier.size(34.dp))
                Spacer(Modifier.height(6.dp))
                Text(stringResource(R.string.circle_download_size, android.text.format.Formatter.formatShortFileSize(context, evictedBytes)),
                    color = HavenTheme.textPrimary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(2.dp))
                Text(stringResource(R.string.circle_removed_to_save_space), color = HavenTheme.textSecondary, fontSize = 11.sp)
            }
            // We are holding the picture and no bookkeeping flag says anything is wrong: the bytes are
            // simply not here YET. That is the ordinary progressive-load case and it needs no chrome —
            // the sharp thumb is already on screen and the full-res tile replaces it when it lands, so
            // the media just gets sharper on its own. This used to fall through to the spinner below,
            // which is how a perfectly healthy, perfectly visible photo ended up wearing "Media still
            // loading…". A status line only earns its place when the tile would otherwise be empty.
            // Apple parity (MissingMediaPlaceholder).
            thumbBmp != null -> Unit
            else -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                androidx.compose.material3.CircularProgressIndicator(
                    color = HavenTheme.pink, strokeWidth = 2.dp, modifier = Modifier.size(22.dp))
                Spacer(Modifier.height(8.dp))
                Text(if (isVideo) stringResource(R.string.circle_video_still_loading) else stringResource(R.string.circle_media_still_loading),
                    color = HavenTheme.textSecondary, fontSize = 12.sp)
            }
        }
    }
}

/** A small media thumbnail (image or a video tile with a play glyph), tappable to open. */
@Composable
private fun MediaThumb(circleId: String, ref: String, modifier: Modifier, onOpen: () -> Unit) {
    var gifMenu by remember(ref) { mutableStateOf(false) }
    Box(modifier.clip(RoundedCornerShape(12.dp)).combinedClickable(
        onClick = { onOpen() },
        onLongClick = { if (com.blaineam.haven.core.AnimatedRefs.isAnimated(ref)) gifMenu = true },
    )) {
        GifSaveMenu(circleId, ref, gifMenu) { gifMenu = false }
        // Honors a flag federated by a member whose platform has an analyzer (iOS parity).
        SensitiveGuard(circleId, ref, cornerRadius = 12) { _ ->
            Box(Modifier.fillMaxSize()) {
                MediaImage(circleId, ref, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                // Glyph only when the bytes are here — else the missing-media placeholder owns the tile.
                if (LocalMedia.isVideo(ref) && LocalMedia.has(ref)) {
                    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.18f)), contentAlignment = Alignment.Center) {
                        // White-on-scrim over media — not a theme surface.
                        Icon(Icons.Filled.PlayCircle, stringResource(R.string.circle_play_cd), tint = Color.White, modifier = Modifier.size(40.dp))
                    }
                }
            }
        }
    }
}

/** The ⋯ beside a comment of mine. Unsend takes back everything in it, a GIF too, for everyone (iOS `ownCommentActions`). */
@Composable
internal fun CommentOptions(onUnsend: () -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        Icon(Icons.Filled.MoreVert, stringResource(R.string.circle_comment_options_cd), tint = HavenTheme.textSecondary,
            modifier = Modifier.padding(start = 6.dp).size(18.dp).clip(CircleShape).clickable { open = true })
        DropdownMenu(expanded = open, onDismissRequest = { open = false }, modifier = Modifier.background(HavenTheme.card)) {
            DropdownMenuItem(
                text = { Text(stringResource(R.string.circle_comment_unsend), color = Color(0xFFF87171)) },
                onClick = { open = false; onUnsend() },
            )
        }
    }
}

/** Renders a `geo:` location ref as a chip; tap to open the spot in the system maps app. */
@Composable
fun LocationChip(ref: String) {
    val context = LocalContext.current
    val pin = com.blaineam.haven.core.LocationShare.parse(ref) ?: return
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(HavenTheme.card)
        .clickable {
            // Prefer the native maps app via a geo: URI, but many devices (e.g. the Nokia 6.1 with
            // no Google Maps) have NOTHING registered for the bare geo: scheme, so the intent silently
            // no-ops. Resolve first; if nothing handles it (or it throws), fall back to a plain
            // https maps URL any browser can open.
            val geoUri = android.net.Uri.parse("geo:${pin.lat},${pin.lon}?q=${pin.lat},${pin.lon}(${android.net.Uri.encode(pin.label)})")
            val geoIntent = android.content.Intent(android.content.Intent.ACTION_VIEW, geoUri)
            val handled = geoIntent.resolveActivity(context.packageManager) != null &&
                runCatching { context.startActivity(geoIntent) }.isSuccess
            if (!handled) {
                val webUri = android.net.Uri.parse(
                    "https://www.google.com/maps/search/?api=1&query=${pin.lat},${pin.lon}")
                runCatching { context.startActivity(android.content.Intent(android.content.Intent.ACTION_VIEW, webUri)) }
            }
        }
        .padding(horizontal = 14.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(36.dp).clip(CircleShape).background(HavenTheme.pink.copy(alpha = 0.2f)), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Place, null, tint = HavenTheme.pink, modifier = Modifier.size(20.dp))
        }
        Spacer(Modifier.size(10.dp))
        Column(Modifier.weight(1f)) {
            Text(pin.label, color = HavenTheme.textPrimary, fontSize = 14.sp, fontWeight = androidx.compose.ui.text.font.FontWeight.Medium, maxLines = 1)
            Text(stringResource(R.string.circle_tap_to_open_maps), color = HavenTheme.textSecondary, fontSize = 11.sp)
        }
    }
}

/**
 * A ref's aspect ratio (w/h), or null while it's still being read / unknowable.
 *
 * SEEDED from the persisted size map, so a card whose media has been seen before computes the right
 * height on its FIRST layout pass. Starting at null meant every card laid out at [DEFAULT_ASPECT] and
 * then jumped to its real shape once the size resolved off-thread — which shoves every card below it
 * up or down the screen mid-scroll, once per item. Only a genuinely unknown ref pays the off-thread
 * read (LocalMedia.pixelSize is blocking), and its answer is banked for good.
 */
@Composable
internal fun rememberAspect(circleId: String, ref: String): Float? {
    val seed = remember(ref) { LocalMedia.cachedAspect(ref) }
    var aspect by remember(ref, circleId) { mutableStateOf(seed) }
    // Re-ask on a feed bump WHILE still unknown: a video has no readable size until it's been decrypted
    // to cache, so the one that lands mid-session settles then instead of staying at the fallback.
    val fv = com.blaineam.haven.core.HavenNet.feedVersion.value
    LaunchedEffect(ref, circleId, if (aspect == null) fv else 0) {
        if (aspect != null) return@LaunchedEffect
        aspect = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            LocalMedia.pixelSize(circleId, ref)?.let { (w, h) -> if (h > 0) w.toFloat() / h else null }
        }
    }
    return aspect
}

internal const val DEFAULT_ASPECT = 4f / 3f

/** Above this sealed size the feed won't autoplay a clip. Scrolling past something shouldn't buy a
 *  hundreds-of-MB native decrypt + cache write the user never asked for; over the cap the page keeps
 *  its poster + play glyph and the tap-to-open viewer (an explicit intent) does the work instead. */
private const val FEED_AUTOPLAY_MAX_BYTES = 128L * 1024 * 1024

/** Tallest a feed media tile may get before it starts eating the whole screen (iOS parity: a portrait
 *  phone lets a tall photo fill the column; wider layouts fit it inside a shorter cap). */
@Composable
internal fun mediaMaxHeight(): androidx.compose.ui.unit.Dp {
    val cfg = androidx.compose.ui.platform.LocalConfiguration.current
    return if (cfg.screenWidthDp < cfg.screenHeightDp) 620.dp else 420.dp
}

/**
 * The carousel's page shape (parity with iOS `carouselAspect`). A uniform set keeps its exact aspect;
 * a MIXED set takes the TALLEST item's so no page is ever cropped — clamped so one 9:16 clip can't
 * squeeze the whole card into a narrow column (the other pages letterbox onto their backdrop instead).
 */
internal fun carouselAspect(aspects: List<Float>): Float {
    val first = aspects.firstOrNull() ?: return DEFAULT_ASPECT
    val tallest = aspects.minOrNull() ?: DEFAULT_ASPECT
    val uniform = aspects.all { kotlin.math.abs(it - first) < 0.06f }
    return if (uniform) tallest else tallest.coerceIn(0.8f, 1.91f)
}

/**
 * A blurred, centre-cropped copy of the media filling the page behind the fitted copy, so a
 * letterboxed portrait reads as an extension of the content instead of a slab of card grey.
 *
 * The source is the page's OWN bitmap, not a second load: it's already resident, it costs no extra
 * decrypt, and the backdrop therefore cannot go missing while the page has something to draw. On 31+
 * `Modifier.blur` is a RenderEffect on a graphicsLayer — it blurs the (page-sized) layer, so a bigger
 * source costs nothing. Below 31 there's no RenderEffect and Modifier.blur silently no-ops, so fake it
 * by upscaling a tiny copy — derived once per bitmap, never per frame.
 */
@Composable
internal fun MediaBackdrop(source: ImageBitmap, modifier: Modifier = Modifier) {
    val blurable = android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S
    val src = if (blurable) source else remember(source) { source.downscaled(24) }
    Image(
        src, contentDescription = null,
        modifier = modifier.then(if (blurable) Modifier.blur(24.dp) else Modifier),
        contentScale = ContentScale.Crop,   // fill the page; the fitted copy sits on top
    )
}

/** The still a video came with, for as long as there is no frame of its own: one that hasn't been played here isn't
 *  decrypted, so it has none, and its page was a plain card. */
@Composable
private fun rememberVideoStill(circleId: String, ref: String, wanted: Boolean): ImageBitmap? {
    var still by remember(ref, circleId) { mutableStateOf<ImageBitmap?>(null) }
    val fv = com.blaineam.haven.core.HavenNet.feedVersion.value
    LaunchedEffect(ref, circleId, wanted, if (still == null) fv else 0) {
        if (!wanted || still != null) return@LaunchedEffect
        still = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            com.blaineam.haven.core.HavenNet.stillRefFor(ref)?.takeIf { LocalMedia.has(it) }
                ?.let { LocalMedia.displayBitmap(circleId, it, 0, 0, com.blaineam.haven.core.BitmapSizing.Fit.FIT)?.asImageBitmap() }
        }
    }
    return if (wanted) still else null
}

/** A tiny copy of a bitmap — the pre-31 blur stand-in, where the upscale itself IS the blur. */
private fun ImageBitmap.downscaled(maxDim: Int): ImageBitmap {
    // Feed bitmaps are HARDWARE (LocalMedia.displayBitmap); scaling one needs a readable copy.
    val b = asAndroidBitmap().let {
        if (it.config == android.graphics.Bitmap.Config.HARDWARE) it.copy(android.graphics.Bitmap.Config.ARGB_8888, false) ?: return this
        else it
    }
    val s = maxDim.toFloat() / maxOf(b.width, b.height)
    if (s >= 1f) return this
    return android.graphics.Bitmap
        .createScaledBitmap(b, maxOf(1, (b.width * s).toInt()), maxOf(1, (b.height * s).toInt()), true)
        .asImageBitmap()
}

/**
 * One media page: the item fitted WHOLE inside a `containerAspect`-shaped box over its own blurred
 * backdrop, so the letterboxed area reads as the media's own colours instead of the card's grey.
 * The backdrop is drawn ONLY on a real aspect mismatch — media that already fills pays nothing.
 *
 * A video autoplays inline only while [playing] — i.e. only the visible page of the ONE centred post
 * (see the feed's `centeredPost`). A LazyColumn composes several posts at once, so playing every
 * composed page would mean N MediaPlayers decoding while you scroll; iOS avoids that same cost by
 * only ever playing the centred card's visible page. Everything else stays a poster + play glyph.
 */
@Composable
private fun MediaPage(circleId: String, ref: String, containerAspect: Float?, playing: Boolean,
                      forceMuted: Boolean = false, onOpen: () -> Unit) {
    // A document isn't media — there is nothing to decode, letterbox or autoplay, and everything
    // below assumes there is. It gets its own page, the same way Apple's pager hands a `file_` ref
    // to PostFileAttachmentPage.
    if (LocalMedia.isFile(ref)) { FileAttachmentPage(circleId, ref); return }
    val aspect = rememberAspect(circleId, ref)
    val isVideo = LocalMedia.isVideo(ref)
    val dataSaverContext = androidx.compose.ui.platform.LocalContext.current
    val dataSaver = runCatching {
        com.blaineam.haven.core.ProfileStore.get(dataSaverContext).dataSaverActive
    }.getOrDefault(false)
    // Observe download progress so a super-data-saver poster tap re-renders into play once bytes land.
    com.blaineam.haven.core.HavenNet.downloadingMedia
    com.blaineam.haven.core.HavenNet.feedVersion.value
    val hasBytes = remember(ref, com.blaineam.haven.core.HavenNet.feedVersion.value) { LocalMedia.has(ref) }
    val downloading = com.blaineam.haven.core.HavenNet.downloadingMedia.contains(ref)
    // Decrypting is what MAKES the poster + backdrop possible (videoPoster can only read an already
    // decrypted cache file), so the active page decrypts here rather than only inside VideoTile —
    // whose own videoFile() then just hits the cache. Never eager: only the ONE active page pays it.
    // Super data saver: never decrypt for autoplay — only after the user opens the viewer (onOpen).
    var vid by remember(ref, circleId) { mutableStateOf<java.io.File?>(null) }
    LaunchedEffect(ref, circleId, playing, dataSaver) {
        if (!playing || !isVideo || vid != null || dataSaver) return@LaunchedEffect
        // Scroll away first and this coroutine is cancelled — the assignment never lands and no
        // player is ever built for a page that's no longer active.
        vid = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            val size = LocalMedia.sealedSize(ref)
            if (size > FEED_AUTOPLAY_MAX_BYTES) null else LocalMedia.videoFile(circleId, ref)
        }
    }
    // ONE decode for the page AND its backdrop — they draw the same pixels, so the backdrop can never
    // silently drop out from under media that IS showing. Re-asked once `vid` lands: that decrypt is
    // precisely what turns a video's poster from null into a real frame.
    val pageBox = remember { mutableStateOf(androidx.compose.ui.unit.IntSize.Zero) }
    val (frame, done) = rememberMediaBitmap(circleId, ref, reloadKey = vid, box = pageBox.value,
        fit = com.blaineam.haven.core.BitmapSizing.Fit.FIT)
    val bmp = frame ?: rememberVideoStill(circleId, ref, wanted = isVideo && hasBytes && frame == null)
    // `containerAspect` MUST be the page's real (measured) shape, never the media's own — comparing the
    // media against itself always yields ~0 and the backdrop could never draw. null = draw it regardless
    // (the single-media path: if the media does fill the page, the backdrop is simply covered).
    val letterboxes = when {
        containerAspect == null -> true
        // An un-played video has no known aspect yet — assume it letterboxes; that's the tall-clip case.
        aspect == null -> isVideo
        else -> kotlin.math.abs(aspect - containerAspect) > 0.02f
    }
    // clip() keeps the fill copy from bleeding onto the neighbouring page.
    var gifMenu by remember(ref) { mutableStateOf(false) }
    Box(
        Modifier.fillMaxSize().reportBox(pageBox).clip(RoundedCornerShape(16.dp)).combinedClickable(
            onClick = {
                // Super data saver / not-yet-fetched video: tap play means pull the bytes, then open
                // the viewer so it actually plays. Without this, a poster still was a dead end.
                if (isVideo && !hasBytes) {
                    com.blaineam.haven.core.HavenNet.downloadEvicted(ref)
                }
                onOpen()
            },
            onLongClick = { if (com.blaineam.haven.core.AnimatedRefs.isAnimated(ref)) gifMenu = true },
        ),
    ) {
        GifSaveMenu(circleId, ref, gifMenu) { gifMenu = false }
      // Honors a flag federated by a member whose platform has an analyzer (iOS parity). A covered
      // video must NOT autoplay: a blur hides the picture but not the sound.
      SensitiveGuard(circleId, ref, cornerRadius = 16) { covered ->
        val plays = playing && isVideo && vid != null && !covered
        Box(Modifier.fillMaxSize()) {
            // Drawn under everything and never clickable → it can't intercept a tap or the pager's drag.
            if (letterboxes && bmp != null) MediaBackdrop(bmp, Modifier.matchParentSize())
            if (plays) {
                // VideoTile fits the clip inside the bounds it's GIVEN (its own matrix transform), so
                // handing it the page verbatim letterboxes the video onto the backdrop exactly like a
                // photo — the page keeps its own pageHeight/pageAspect sizing either way.
                VideoTile(circleId, ref, Modifier.matchParentSize(), resolved = vid, forceMuted = forceMuted)
            } else {
                MediaBitmapContent(circleId, ref, bmp, done, Modifier.fillMaxSize(), ContentScale.Fit)
                // Super data saver: always show a play affordance on a video still (poster) so the
                // user can opt into the download. When bytes are already local, same glyph.
                // Suppress only when the missing-media placeholder owns the tile (no still yet).
                if (isVideo && (hasBytes || bmp != null || downloading)) {
                    // A scrim only behind the glyph — a full-page one would grey out the backdrop we just drew.
                    Box(Modifier.align(Alignment.Center).size(52.dp).clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.35f)), contentAlignment = Alignment.Center) {
                        if (downloading && !hasBytes) {
                            androidx.compose.material3.CircularProgressIndicator(
                                color = Color.White, strokeWidth = 2.dp, modifier = Modifier.size(28.dp))
                        } else {
                            // White-on-scrim over media — not a theme surface.
                            Icon(Icons.Filled.PlayCircle, stringResource(R.string.circle_play_cd), tint = Color.White, modifier = Modifier.size(40.dp))
                        }
                    }
                }
            }
        }
      }
    }
}

/** A full-width swipeable pager with page dots — the ≤10-item layout, any mix of aspect ratios. */
@Composable
private fun MediaCarousel(circleId: String, refs: List<String>, videoActive: Boolean,
                          forceMuted: Boolean = false, onOpen: (Int) -> Unit) {
    val aspects = refs.map { rememberAspect(circleId, it) ?: DEFAULT_ASPECT }
    val aspect = carouselAspect(aspects)
    val pager = androidx.compose.foundation.pager.rememberPagerState(initialPage = 0) { refs.size }
    val cap = mediaMaxHeight()
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val h = minOf(cap, maxWidth / aspect)
        // The page's REAL shape — what each item letterboxes against. Equal to `aspect` until the cap
        // bites, and wider than it after.
        val pageAspect = maxWidth / h
        Box(Modifier.fillMaxWidth().height(h).clip(RoundedCornerShape(16.dp))) {
            androidx.compose.foundation.pager.HorizontalPager(state = pager, modifier = Modifier.fillMaxSize()) { page ->
                // Only the SETTLED page of an active card plays — the pager keeps neighbours composed
                // mid-swipe, and currentPage flips only once a page has actually won the viewport.
                MediaPage(circleId, refs[page], pageAspect, playing = videoActive && page == pager.currentPage,
                          forceMuted = forceMuted) {
                    onOpen(page)
                }
            }
            Row(
                Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                repeat(refs.size) { i ->
                    Box(
                        Modifier.size(6.dp).clip(CircleShape)
                            // Page dots sit on the media itself — always white.
                            .background(Color.White.copy(alpha = if (i == pager.currentPage) 0.95f else 0.4f)),
                    )
                }
            }
        }
    }
}

@Composable
fun MediaGallery(circleId: String, refs: List<String>, videoActive: Boolean = false,
                 forceMuted: Boolean = false, onOpen: (Int) -> Unit) {
    // A location-only post has a non-empty `media` but NO real media — anything here would be an
    // empty grey box, so it must render nothing at all.
    if (refs.isEmpty()) return
    if (refs.size == 1) {
        // Fit the media whole (no crop) inside a page that SPANS the card, as tall as the media needs
        // up to the cap — sizing the page to the media's aspect would shrink it to a narrow centre
        // column on a wide layout and put the card's grey either side of it. Backdrop always on: pass
        // null rather than the media's own aspect, which would compare against itself and never draw.
        val aspect = rememberAspect(circleId, refs[0]) ?: DEFAULT_ASPECT
        val cap = mediaMaxHeight()
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            Box(Modifier.fillMaxWidth().height(minOf(cap, maxWidth / aspect))) {
                MediaPage(circleId, refs[0], null, playing = videoActive, forceMuted = forceMuted) { onOpen(0) }
            }
        }
        return
    }
    if (refs.size <= 10) {
        // Mixed aspects no longer force the grid — each page fits inside a shared shape and its own
        // blurred backdrop masks the difference, which beats a 2-photo masonry.
        MediaCarousel(circleId, refs, videoActive, forceMuted, onOpen)
        return
    }
    androidx.compose.foundation.lazy.grid.LazyHorizontalGrid(
        rows = androidx.compose.foundation.lazy.grid.GridCells.Fixed(2),
        modifier = Modifier.fillMaxWidth().height(264.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        gridItems(refs) { ref ->
            MediaThumb(circleId, ref, Modifier.size(129.dp)) { onOpen(refs.indexOf(ref)) }
        }
    }
}

/**
 * A received document, in the feed and in DMs — Apple's `PostFileAttachmentPage` counterpart.
 *
 * "Open" stages a decrypted copy and hands it to whatever app on the device handles the type;
 * "Share" passes it to another app to keep. Both need the blob to be on THIS device, so a
 * not-yet-downloaded attachment offers to fetch it instead of failing at the tap.
 */
@Composable
private fun FileAttachmentPage(circleId: String, ref: String) {
    val context = LocalContext.current
    val feedTick = com.blaineam.haven.core.HavenNet.feedVersion.value
    val here = remember(ref, feedTick) { LocalMedia.has(ref) }
    val downloading = com.blaineam.haven.core.HavenNet.downloadingMedia.contains(ref)
    val defaultFileName = stringResource(R.string.circle_file_attachment_default)
    // The name lives INSIDE the archive, so reading it means a decrypt — off the main thread, once.
    val name by androidx.compose.runtime.produceState(defaultFileName, ref, circleId, here) {
        value = if (!here) defaultFileName else kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            com.blaineam.haven.core.FileAttachments.displayName(context, circleId, ref)
        }
    }
    val size = remember(ref, feedTick) { LocalMedia.sizeOf(ref) }
    var failed by remember(ref) { mutableStateOf(false) }

    Box(Modifier.fillMaxSize().clip(RoundedCornerShape(16.dp)).background(HavenTheme.card),
        contentAlignment = Alignment.Center) {
        Column(horizontalAlignment = Alignment.CenterHorizontally,
               modifier = Modifier.padding(horizontal = 20.dp)) {
            Icon(Icons.AutoMirrored.Filled.InsertDriveFile, null, tint = HavenTheme.pink, modifier = Modifier.size(44.dp))
            Spacer(Modifier.height(8.dp))
            Text(name, color = HavenTheme.textPrimary, fontSize = 15.sp,
                 maxLines = 2, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center)
            if (size > 0) {
                Text(android.text.format.Formatter.formatShortFileSize(context, size),
                     color = HavenTheme.textSecondary, fontSize = 12.sp)
            }
            Spacer(Modifier.height(12.dp))
            if (!here) {
                PillAction(if (downloading) stringResource(R.string.circle_getting_it) else stringResource(R.string.circle_download_action), enabled = !downloading) {
                    com.blaineam.haven.core.HavenNet.downloadEvicted(ref)
                }
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    PillAction(stringResource(R.string.circle_open_action)) {
                        failed = !com.blaineam.haven.core.FileAttachments.open(context, circleId, ref)
                    }
                    PillAction(stringResource(R.string.common_share), filled = false) {
                        failed = !com.blaineam.haven.core.FileAttachments.share(context, circleId, ref)
                    }
                }
            }
            if (failed) {
                Spacer(Modifier.height(6.dp))
                Text(stringResource(R.string.circle_couldnt_open_file), color = HavenTheme.textSecondary, fontSize = 12.sp)
            }
        }
    }
}

@Composable
private fun PillAction(label: String, filled: Boolean = true, enabled: Boolean = true, onClick: () -> Unit) {
    Text(
        label,
        color = when {
            !enabled -> HavenTheme.textSecondary
            filled -> Color.White
            else -> HavenTheme.pink
        },
        fontSize = 14.sp,
        fontWeight = FontWeight.SemiBold,
        modifier = Modifier.clip(RoundedCornerShape(20.dp))
            .background(if (filled && enabled) HavenTheme.pink else HavenTheme.background)
            .clickable(enabled = enabled) { onClick() }
            .padding(horizontal = 18.dp, vertical = 9.dp),
    )
}

/**
 * Full-screen media viewer: swipe between items, tap/back to close.
 *
 * AUDIO (Apple parity — see MediaZoomViewer). The post's song keeps playing while you page through
 * its photos: the viewer is the same post, bigger, not a sheet covering it. A video page whose clip
 * carries its own audible track takes the stage — the song pauses and comes back the moment you page
 * off it — and the song chip in the bottom-start corner is the song's own mute, separate from the
 * clip's speaker in the bottom-end corner.
 *
 * [music] is null for media with no post behind it (a DM attachment, a comment's photo), which is
 * the pre-existing behaviour: nothing to keep playing, nothing to duck.
 */
@Composable
fun MediaViewer(
    circleId: String,
    refs: List<String>,
    startIndex: Int,
    music: TrackRefFfi? = null,
    authorMutedVideo: Boolean = false,
    onClose: () -> Unit,
) {
    val pager = androidx.compose.foundation.pager.rememberPagerState(initialPage = startIndex) { refs.size }
    val context = LocalContext.current
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    var saved by remember { mutableStateOf(false) }
    val profile = remember { ProfileStore.get(context) }
    // The song's mute, and ONLY the song's — deliberately not the global video-sound toggle, which
    // would also change every clip in the feed and persist long after this viewer closed.
    var musicMuted by remember { mutableStateOf(false) }
    // An explicit tap on the clip's speaker, which overrides the automatic choice below. Null until
    // tapped, so paging decides for itself until the user says otherwise.
    var videoSoundChoice by remember { mutableStateOf<Boolean?>(null) }
    // Does this clip actually carry an audible track? Probed off-main per ref and cached — only a
    // clip that CAN be heard should take the stage from a song.
    val clipHasAudio = remember { mutableStateMapOf<String, Boolean>() }
    // Pinch-to-zoom + pan on the current photo (parity with iOS PostMedia). Resets on page change; while
    // zoomed, drag pans the image instead of swiping to the next item.
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    LaunchedEffect(pager.currentPage) { scale = 1f; offset = Offset.Zero }
    // Tap-to-close applies to photo pages (tap the letterbox to dismiss); on a video page we let the
    // VideoView's own MediaController + the sound toggle own all taps, and dismissal goes through the
    // explicit Close button — otherwise a stray tap on the video would close the viewer.
    val onVideoPage = refs.getOrNull(pager.currentPage)?.let { LocalMedia.isVideo(it) } == true
    val curRefForAudio = refs.getOrNull(pager.currentPage)
    // Ask the file whether the clip on screen can be heard, once per ref. On IO: it opens the file
    // and reads its metadata, which is exactly the kind of work that stutters a page swipe.
    LaunchedEffect(curRefForAudio, circleId) {
        val ref = curRefForAudio ?: return@LaunchedEffect
        if (!LocalMedia.isVideo(ref) || clipHasAudio.containsKey(ref)) return@LaunchedEffect
        val has = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            LocalMedia.videoFile(circleId, ref)?.let { LocalMedia.hasAudioTrack(it) } ?: false
        }
        clipHasAudio[ref] = has
    }
    // The rule table both clients share — see core/ViewerAudioPolicy (and its Swift twin), where the
    // behaviour is written down and covered by tests.
    val policy = com.blaineam.haven.core.ViewerAudioPolicy(
        hasSong = music != null,
        musicMuted = musicMuted,
        onVideoPage = onVideoPage,
        clipCarriesAudio = clipHasAudio[curRefForAudio] == true,
        authorMutedVideo = authorMutedVideo,
        explicitVideoChoice = videoSoundChoice,
        globalVideoSoundOn = profile.videoSoundOn,
        callActive = com.blaineam.haven.core.CallManager.callInProgress,
    )
    val videoAudible = policy.videoAudible
    // Pause the song under a clip that is taking the stage, and hand it back on the way off. The
    // song itself is driven by the card's MusicChip, which keeps playing under this overlay — that
    // is what makes "keep listening while I look at the photos" work at all.
    // `playingUrl` is a key, not just a read: MusicChip resolves the 30-second preview URL
    // asynchronously and its own effect then calls MusicPlayer.play, which RESETS pausedByUser. Open
    // the viewer before that lands, page onto a talking clip, and the song would start over the top
    // of it. Re-applying when playback actually begins closes that window.
    LaunchedEffect(music, policy.musicAudible, MusicPlayer.playingUrl) {
        if (music == null) return@LaunchedEffect
        MusicPlayer.setUserPaused(!policy.musicAudible)
    }
    Box(
        Modifier.fillMaxSize().background(Color.Black)
            .then(if (onVideoPage) Modifier else Modifier.clickable { onClose() }),
    ) {
        androidx.compose.foundation.pager.HorizontalPager(
            state = pager,
            modifier = Modifier.fillMaxSize(),
            userScrollEnabled = scale <= 1f,
        ) { page ->
            val ref = refs[page]
            android.util.Log.i("VideoTile", "VIEWER page=$page ref=$ref isVideo=${LocalMedia.isVideo(ref)}")
            if (LocalMedia.isVideo(ref)) {
                // Full-screen player: VideoTile autoplays (start() in onPreparedListener), loops, has an
                // onErrorListener logging to tag "VideoTile", and a sound toggle. This is why grid videos
                // opened via the pager now actually play instead of showing the play-glyph still.
                VideoTile(
                    circleId, ref, Modifier.fillMaxSize(),
                    soundOverride = videoAudible && page == pager.currentPage,
                    onToggleSound = {
                        val want = !videoAudible
                        videoSoundChoice = want
                        profile.videoSoundOn = want
                    },
                )
            } else {
                MediaImage(
                    circleId, ref,
                    Modifier.fillMaxSize()
                        .pointerInput(Unit) {
                            detectTransformGestures { _, pan, zoom, _ ->
                                scale = (scale * zoom).coerceIn(1f, 5f)
                                offset = if (scale > 1f) offset + pan else Offset.Zero
                            }
                        }
                        .graphicsLayer(scaleX = scale, scaleY = scale, translationX = offset.x, translationY = offset.y),
                    contentScale = ContentScale.Fit,
                )
            }
        }
        // statusBarsPadding: this viewer draws under the status bar, whose window swallows taps in
        // that strip — leaving Close visibly present but dead at its centre. Same bug the QR
        // scanner had.
        Box(Modifier.align(Alignment.TopStart).statusBarsPadding().padding(16.dp).size(42.dp).clip(CircleShape)
            .background(Color.Black.copy(alpha = 0.4f)).clickable { onClose() }, contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Close, stringResource(R.string.common_close), tint = Color.White)
        }
        // Top-right actions: keep-on-device (pin) + save to Photos.
        Row(Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(16.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            // "Keep on this device" — exempts this blob from every cleanup path (device pin, #2). Reads
            // PinnedMediaStore.refs (observable) so the glyph reflects the current state.
            val curRef = refs.getOrNull(pager.currentPage)
            val pinned = curRef != null && com.blaineam.haven.core.PinnedMediaStore.refs.contains(curRef)
            Box(Modifier.size(42.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.4f))
                .clickable { curRef?.let { com.blaineam.haven.core.PinnedMediaStore.togglePin(listOf(it)) } },
                contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.PushPin, if (pinned) stringResource(R.string.circle_kept_on_device) else stringResource(R.string.circle_keep_on_device),
                    tint = if (pinned) HavenTheme.pink else Color.White)
            }
            // Save this item to Photos.
            Box(Modifier.size(42.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.4f))
                .clickable {
                    val ref = refs[pager.currentPage]
                    scope.launch {
                        saved = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                            LocalMedia.loadAnyCircle(ref)?.let { com.blaineam.haven.core.MediaSaver.save(context, it, LocalMedia.isVideo(ref)) } ?: false
                        }
                    }
                }, contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.Download, stringResource(R.string.circle_save_to_photos_cd), tint = Color.White)
            }
        }
        // The song paired with this post, named and mutable without leaving the viewer. Bottom START
        // so it never collides with the clip's speaker chip on a video page — two separate sources,
        // two separate controls, never the same corner.
        if (music != null) {
            val songAudible = policy.musicAudible
            Row(
                Modifier.align(Alignment.BottomStart).navigationBarsPadding().padding(16.dp)
                    .widthIn(max = 260.dp).clip(RoundedCornerShape(20.dp))
                    .background(Color.Black.copy(alpha = 0.45f))
                    .clickable { musicMuted = !musicMuted }
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(Icons.Filled.MusicNote, null, tint = HavenTheme.pink, modifier = Modifier.size(16.dp))
                Text(
                    if (music.artist.isBlank()) music.title else "${music.title} · ${music.artist}",
                    color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.Medium,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false),
                )
                Icon(
                    if (songAudible) Icons.AutoMirrored.Filled.VolumeUp else Icons.AutoMirrored.Filled.VolumeOff,
                    stringResource(R.string.circle_toggle_sound_cd), tint = Color.White, modifier = Modifier.size(16.dp),
                )
            }
        }
        // The viewer's surface is Color.Black in both modes — all its chrome stays white.
        if (refs.size > 1) Text(stringResource(R.string.circle_page_indicator, pager.currentPage + 1, refs.size), color = Color.White, fontSize = 13.sp,
            modifier = Modifier.align(Alignment.TopCenter).padding(top = 24.dp))
        if (saved) {
            LaunchedEffect(Unit) { kotlinx.coroutines.delay(1500); saved = false }
            Text(stringResource(R.string.circle_saved_to_photos), color = Color.White, fontSize = 13.sp,
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 40.dp).clip(RoundedCornerShape(20.dp))
                    .background(Color.Black.copy(alpha = 0.6f)).padding(horizontal = 16.dp, vertical = 8.dp))
        }
    }
}

/** Feed-circle switcher: tap the title for a dropdown of your circles + "New circle". */
@Composable
private fun CircleSwitcher(activeId: String, circlesVersion: Int, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    var menu by remember { mutableStateOf(false) }
    var showCreate by remember { mutableStateOf(false) }
    var showManage by remember { mutableStateOf(false) }
    val circles = remember(circlesVersion) { HavenNet.feedCircles() }
    val name = remember(activeId, circlesVersion) { HavenNet.circleName(activeId) }
    Box(modifier) {
        Row(verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.clip(RoundedCornerShape(10.dp)).clickable { menu = true }) {
            // weight(fill = false) so a SHORT name still hugs its text (the caret sits right after
            // it) while a long one is capped at the space the bar can spare and ellipsizes there.
            BrandText(name, Modifier.weight(1f, fill = false), fontSize = 24,
                maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Start)
            Icon(androidx.compose.material.icons.Icons.Filled.ArrowDropDown, stringResource(R.string.circle_switch_circle_cd), tint = HavenTheme.pink)
        }
        androidx.compose.material3.DropdownMenu(
            expanded = menu, onDismissRequest = { menu = false }, modifier = Modifier.background(HavenTheme.card),
        ) {
            circles.forEach { c ->
                androidx.compose.material3.DropdownMenuItem(
                    // Through circleName, not c.name — the switcher is a display site, so a circle
                    // I've privately renamed must read the same here as it does in the header.
                    // memberCount is a uniffi u32 -> kotlin.UInt, which BOXES as kotlin.UInt and not as
                    // Integer. Android's %d formatter rejects that with IllegalFormatConversionException,
                    // so rendering this row crashed the app outright every time the switcher opened.
                    text = { Text(stringResource(R.string.circle_name_member_count, HavenNet.circleName(c.id), c.memberCount.toInt()), color = HavenTheme.textPrimary) },
                    onClick = { HavenNet.setActiveCircle(c.id); menu = false },
                )
            }
            androidx.compose.material3.HorizontalDivider(color = HavenTheme.cardBorder)
            androidx.compose.material3.DropdownMenuItem(
                text = { Text(stringResource(R.string.circle_settings_menu_item), color = HavenTheme.textPrimary) },
                onClick = { menu = false; showManage = true },
            )
            val locked = com.blaineam.haven.core.CircleLock.isLocked(activeId)
            androidx.compose.material3.DropdownMenuItem(
                text = { Text(if (locked) stringResource(R.string.circle_unlock_circle_menu) else stringResource(R.string.circle_lock_circle_menu), color = HavenTheme.textPrimary) },
                onClick = { com.blaineam.haven.core.CircleLock.setLocked(context, activeId, !locked); menu = false },
            )
            val anyHidden = com.blaineam.haven.core.HiddenStore.hidden.size
            val showingHidden by com.blaineam.haven.core.HiddenStore.showHidden
            if (anyHidden > 0) {
                androidx.compose.material3.DropdownMenuItem(
                    text = { Text(if (showingHidden) stringResource(R.string.circle_hide_hidden_posts) else stringResource(R.string.circle_show_hidden_posts_format, anyHidden), color = HavenTheme.textPrimary) },
                    onClick = { com.blaineam.haven.core.HiddenStore.toggleShowHidden(); menu = false },
                )
            }
            androidx.compose.material3.DropdownMenuItem(
                text = { Text(stringResource(R.string.circle_new_circle_menu_item), color = HavenTheme.pink) },
                onClick = { menu = false; showCreate = true },
            )
        }
    }
    if (showManage) CircleManageSheet(activeId) { showManage = false }
    if (showCreate) {
        var nm by remember { mutableStateOf("") }
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { showCreate = false }, containerColor = HavenTheme.card,
            title = { Text(stringResource(R.string.circle_new_circle_title), color = HavenTheme.textPrimary) },
            text = {
                OutlinedTextField(value = nm, onValueChange = { nm = it }, singleLine = true,
                    placeholder = { Text(stringResource(R.string.circle_circle_name_label)) },
                    colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink))
            },
            confirmButton = {
                androidx.compose.material3.TextButton(enabled = nm.isNotBlank(),
                    onClick = { HavenNet.createCircle(nm.trim()); showCreate = false }) {
                    Text(stringResource(R.string.circle_create_action), color = HavenTheme.pink)
                }
            },
            dismissButton = { androidx.compose.material3.TextButton(onClick = { showCreate = false }) { Text(stringResource(R.string.common_cancel), color = HavenTheme.textSecondary) } },
        )
    }
}

/** Live connection status: online (iroh) + every active transport (relay / nearby) + a live "syncing"
 *  pulse when media is actively transferring. Tap to open the sync-activity detail sheet. Mirrors the
 *  iOS connection chips but surfaces nearby + active sync, which were previously invisible. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConnectionDot() {
    val online by HavenNet.internetActive
    val started by HavenNet.started
    val relay by HavenNet.relayActive
    val nearby = SyncMetrics.nearbyPeers.intValue
    val pending = SyncMetrics.mediaPending.intValue
    var showDetail by remember { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
        modifier = Modifier.clip(RoundedCornerShape(50)).clickable { showDetail = true }.padding(start = 6.dp, end = 8.dp, top = 4.dp, bottom = 4.dp)) {
        // The node being up == connected to the iroh network; "Connecting" only during startup.
        val color = if (started) Color(0xFF34D399) else Color(0xFFF59E0B)
        Box(Modifier.size(8.dp).clip(CircleShape).background(color))
        // Every label here is softWrap=false. This chip shares a Row with the circle name, and a
        // squeezed Text wraps by CHARACTER — "Connected" became "Co / nn / ec / te / d" and dragged
        // the whole title bar to five lines tall. It must be able to run out of room without ever
        // growing downward; the name beside it is what yields (it ellipsizes).
        Text(if (started) (if (online || relay || nearby > 0) stringResource(R.string.circle_connected) else stringResource(R.string.circle_online)) else stringResource(R.string.circle_connecting),
            color = HavenTheme.textSecondary, fontSize = 11.sp, maxLines = 1, softWrap = false)
        if (relay) Text(stringResource(R.string.circle_relay_suffix), color = Color(0xFF34D399), fontSize = 11.sp, maxLines = 1, softWrap = false)
        if (nearby > 0) Text(stringResource(R.string.circle_nearby_suffix), color = Color(0xFF34D399), fontSize = 11.sp, maxLines = 1, softWrap = false)
        // LIVE active-sync indicator — a small spinner + count whenever media is still transferring.
        if (pending > 0) {
            androidx.compose.material3.CircularProgressIndicator(
                color = Color(0xFFF59E0B), strokeWidth = 1.5.dp,
                modifier = Modifier.size(11.dp))
            Text(stringResource(R.string.circle_syncing_count, pending), color = Color(0xFFF59E0B), fontSize = 11.sp, maxLines = 1, softWrap = false)
        }
    }
    if (showDetail) {
        ModalBottomSheet(
            onDismissRequest = { showDetail = false },
            sheetState = rememberBottomSheetState(initialValue = SheetValue.Hidden, enabledValues = setOf(SheetValue.Hidden, SheetValue.PartiallyExpanded, SheetValue.Expanded)),
            containerColor = HavenTheme.card,
        ) { SyncDetailContent() }
    }
}

/** A small pill by the composer: are this circle's posts actually getting out? Derived from the REAL
 *  pending authored uploads (HavenNet.authoredUploads): "Sending 2 of 5" while they go, "Saved, still
 *  sending N" during backoff, red when offline with nowhere to deliver. A burst that completes says
 *  "Synced" for a moment, then the pill folds away (iOS SyncStatusBadge parity). Event-driven — it
 *  recomposes when the upload counts or connectivity change, not on a 2.5s poll. Tapping it opens
 *  the live sent / received / waiting counters. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SyncStatusBadge(circleId: String) {
    val progress by HavenNet.authoredUploads
    val online by HavenNet.internetActive
    val peers = SyncMetrics.nearbyPeers.intValue
    val status = remember(circleId, progress, online, peers) { HavenNet.syncBadge(circleId, progress) }
    var showDetail by remember { mutableStateOf(false) }
    var justSynced by remember(circleId) { mutableStateOf(false) }
    var previous by remember(circleId) { mutableStateOf(status) }
    LaunchedEffect(status) {
        val was = previous
        previous = status
        // Any newer state cancels a running flash, so decide afresh every time.
        justSynced = status == SyncBadgeState.Synced && was != SyncBadgeState.Synced && was != SyncBadgeState.Local
        if (justSynced) {
            kotlinx.coroutines.delay(2000)
            justSynced = false
        }
    }
    // Only surface the pill when there's something to know. Collapse to nothing when fully synced.
    if (status == SyncBadgeState.Synced && !justSynced) return
    SyncBadgePill(status) { showDetail = true }
    if (showDetail) {
        ModalBottomSheet(
            onDismissRequest = { showDetail = false },
            sheetState = rememberBottomSheetState(initialValue = SheetValue.Hidden, enabledValues = setOf(SheetValue.Hidden, SheetValue.PartiallyExpanded, SheetValue.Expanded)),
            containerColor = HavenTheme.card,
        ) {
            SyncDetailContent()
        }
    }
}

/** The live "sync activity" detail behind the pill — surfaced only when the user taps it, so it's
 *  there to monitor a sync but never clutters (or re-renders) the feed otherwise. Reads the
 *  [SyncMetrics] Compose ints directly so a burst of media events recomposes ONLY this sheet
 *  (iOS SyncDetailView parity: sent / received / waiting + nearby-devices line + live caption). */
@Composable
private fun SyncDetailContent() {
    val out = SyncMetrics.mediaOut.intValue
    val inn = SyncMetrics.mediaIn.intValue
    val pending = SyncMetrics.mediaPending.intValue
    val nearbyPeers = SyncMetrics.nearbyPeers.intValue
    val relay by HavenNet.relayActive
    val online by HavenNet.internetActive
    val nearbyState = HavenNet.nearbyState()
    Column(
        Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, bottom = 28.dp, top = 4.dp),
    ) {
        Text(stringResource(R.string.circle_sync_activity_title), color = HavenTheme.textPrimary, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.size(6.dp))
        // The live headline: are we actively moving media right now, or idle/synced?
        Text(
            if (pending > 0) stringResource(R.string.circle_syncing_items, pending, if (pending == 1) "" else "s") else stringResource(R.string.circle_up_to_date),
            color = if (pending > 0) Color(0xFFF59E0B) else Color(0xFF34D399), fontSize = 13.sp,
        )
        Spacer(Modifier.size(14.dp))
        SyncDetailRow(Icons.Filled.ArrowUpward, stringResource(R.string.circle_media_sent, out))
        Spacer(Modifier.size(10.dp))
        SyncDetailRow(Icons.Filled.ArrowDownward, stringResource(R.string.circle_media_received, inn))
        Spacer(Modifier.size(10.dp))
        SyncDetailRow(Icons.Filled.AccessTime, stringResource(R.string.circle_media_waiting, pending))
        Spacer(Modifier.size(14.dp))
        androidx.compose.material3.HorizontalDivider(color = HavenTheme.cardBorder)
        Spacer(Modifier.size(14.dp))
        Text(stringResource(R.string.circle_transports_title), color = HavenTheme.textSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.size(8.dp))
        // Which paths are actually carrying this device's sync right now.
        SyncDetailRow(
            if (online || relay) Icons.Filled.Wifi else Icons.Filled.WifiOff,
            when { relay -> stringResource(R.string.circle_relay_active); online -> stringResource(R.string.circle_internet_connected); else -> stringResource(R.string.circle_internet_connecting) },
            tint = if (online || relay) HavenTheme.pink else HavenTheme.textSecondary,
            valueColor = if (online || relay) HavenTheme.textPrimary else HavenTheme.textSecondary,
        )
        Spacer(Modifier.size(10.dp))
        val (nearbyIcon, nearbyText) = when (nearbyState) {
            HavenNet.NearbyState.CONNECTED -> Icons.Filled.Wifi to stringResource(R.string.circle_nearby_connected, nearbyPeers, if (nearbyPeers == 1) "" else "s")
            HavenNet.NearbyState.SEARCHING -> Icons.Filled.Wifi to stringResource(R.string.circle_nearby_searching)
            HavenNet.NearbyState.NO_PERMISSION -> Icons.Filled.WifiOff to stringResource(R.string.circle_nearby_no_permission)
            HavenNet.NearbyState.OFF -> Icons.Filled.WifiOff to stringResource(R.string.circle_nearby_off)
        }
        SyncDetailRow(
            nearbyIcon, nearbyText,
            tint = if (nearbyState == HavenNet.NearbyState.CONNECTED) HavenTheme.pink else HavenTheme.textSecondary,
            valueColor = if (nearbyState == HavenNet.NearbyState.CONNECTED) HavenTheme.textPrimary else HavenTheme.textSecondary,
        )
        Spacer(Modifier.size(14.dp))
        Text(
            stringResource(R.string.circle_nearby_explainer),
            color = HavenTheme.textSecondary, fontSize = 12.sp,
        )
    }
}

@Composable
private fun SyncDetailRow(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    text: String,
    tint: Color = HavenTheme.textSecondary,
    valueColor: Color = HavenTheme.textPrimary,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
        Spacer(Modifier.size(10.dp))
        Text(text, color = valueColor, fontSize = 15.sp)
    }
}

/** Plays an attached video from its decrypted cache file, with controls. Videos start MUTED; the
 *  corner button toggles sound for ALL videos (global ProfileStore.videoSoundOn — iOS parity). */
@Composable
fun VideoTile(
    circleId: String, ref: String, modifier: Modifier = Modifier,
    // A caller that already decrypted the clip (the feed, which needs the file for its poster anyway)
    // hands it over, so we skip a frame of the placeholder tile on top of its blurred backdrop.
    resolved: java.io.File? = null,
    // Silent no matter what the global toggle says, and no toggle offered. Set by the story viewer
    // for a clip playing under the author's song, and for one the author muted outright.
    //
    // On Android muting IS enough, and the Apple side's video-only recomposition is deliberately NOT
    // ported: an AVPlayer that owns an audio track joins the audio session even at zero volume, so
    // there the music player's start interrupts the clip and the clip's resume interrupts the song
    // back. MediaPlayer has no such ownership — it only takes the route if someone requests focus on
    // its behalf, and a force-muted tile below never does (see the `audible` effect).
    forceMuted: Boolean = false,
    // The caller has already decided whether this clip may be heard, and its answer REPLACES the
    // global toggle. Set by the full-screen viewer, which weighs the post's song against the clip's
    // own audio: a clip that carries sound takes the stage automatically there, which the global
    // flag (off by default) cannot express. Null = decide from the global toggle, as the feed does.
    soundOverride: Boolean? = null,
    // Who owns the sound button's tap. Null = this tile flips the global toggle itself. The viewer
    // passes its own handler so the tap lands on the choice it is actually reading.
    onToggleSound: (() -> Unit)? = null,
) {
    val context = LocalContext.current
    val profile = remember { ProfileStore.get(context) }
    // DEVICE MUTE IS HONORED, the way Apple honors the silent switch: a phone the user has silenced
    // must not start making noise because they scrolled past a clip. Two signals, because Android
    // splits what iOS's one switch covers — the ringer being silenced, and the media stream itself
    // being at zero. Either means "not now".
    val soundOn = soundOverride ?: (profile.videoSoundOn && !forceMuted)
    var file by remember(ref) { mutableStateOf(resolved) }
    val player = remember(ref) { mutableStateOf<android.media.MediaPlayer?>(null) }
    android.util.Log.i("VideoTile", "COMPOSE ref=$ref circle=${circleId.take(14)} isVideo=${LocalMedia.isVideo(ref)}")
    LaunchedEffect(ref, circleId) {
        if (file != null) return@LaunchedEffect
        file = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            LocalMedia.videoFile(circleId, ref)
        }
        android.util.Log.i("VideoTile", "FILE ref=$ref file=${file?.absolutePath ?: "NULL"} exists=${file?.exists() == true} size=${file?.length() ?: -1}")
        // Super data saver / missing bytes: the feed poster tap may open the viewer before the
        // download finishes. Kick the fetch and wait for feedVersion so we decrypt once it lands.
        // We HOLD the bytes and still could not resolve a file: the copy is undecryptable, not
        // missing. Nothing downstream noticed this — the sweep's probe can miss a large legacy
        // envelope, and the branch below only covers ABSENT bytes — so the tile stayed a grey
        // rectangle forever while every layer reported success. Ask the author to re-seal it.
        if (file == null && LocalMedia.has(ref)) {
            com.blaineam.haven.core.HavenNet.noteMediaUnreadable(ref, circleId)
        }
        if (file == null && !LocalMedia.has(ref)) {
            com.blaineam.haven.core.HavenNet.downloadEvicted(ref)
        }
    }
    // Re-try decrypt when a background download completes.
    val feedV = com.blaineam.haven.core.HavenNet.feedVersion.value
    LaunchedEffect(ref, circleId, feedV) {
        if (file != null || !LocalMedia.has(ref)) return@LaunchedEffect
        file = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            LocalMedia.videoFile(circleId, ref)
        }
    }
    // The feed swaps tiles in and out on every scroll, so a MediaPlayer that outlives its composable
    // would be a per-post decode leak. onSurfaceTextureDestroyed already releases, but it's the
    // VIEW's callback — this is the composition's own guarantee. Whichever fires first nulls the ref.
    androidx.compose.runtime.DisposableEffect(ref) {
        onDispose {
            player.value?.let { runCatching { it.release() } }
            player.value = null
            android.util.Log.i("VideoTile", "DISPOSE ref=$ref")
        }
    }
    // Re-apply the global mute state whenever it flips, a call starts/ends, or the player becomes
    // ready. While a call is ringing/connecting/live the video is FORCED silent (call audio
    // priority); reading callInProgress here subscribes this composable to the call state.
    val callActive = com.blaineam.haven.core.CallManager.callInProgress
    // A tile that is actually going to make noise takes audio focus for as long as it does, and
    // yields on the same house rules as everything else (pause on a transient loss, duck under a
    // notification, stop on a permanent one). A muted tile — which is every tile by default — asks
    // for nothing, so scrolling a feed of silent clips never touches the route.
    var focusDuck by remember(ref) { mutableStateOf(1f) }
    var focusLost by remember(ref) { mutableStateOf(false) }
    val audible = soundOn && !callActive
    val holder = remember(ref) {
        object : com.blaineam.haven.core.AudioFocus.Holder {
            override fun onPause() { focusLost = true }
            override fun onDuck() { focusDuck = 0.2f }
            override fun onResume() { focusLost = false; focusDuck = 1f }
            override fun onStop() { focusLost = true }
        }
    }
    androidx.compose.runtime.DisposableEffect(audible, holder) {
        if (audible) com.blaineam.haven.core.AudioFocus.request(context, holder)
        onDispose { com.blaineam.haven.core.AudioFocus.abandon(context, holder) }
    }
    LaunchedEffect(audible, focusLost, focusDuck, player.value) {
        val v = if (audible && !focusLost) focusDuck else 0f
        runCatching { player.value?.setVolume(v, v) }
    }
    val f = file
    if (f == null) {
        Box(modifier.background(HavenTheme.card).padding(40.dp), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Videocam, stringResource(R.string.circle_video_label), tint = HavenTheme.textSecondary)
        }
    } else {
        Box(modifier) {
            // A TextureView (NOT VideoView/SurfaceView): a SurfaceView doesn't composite inside a Compose
            // overlay/Dialog (z-order + surface-lifecycle issues), so the old player showed a play glyph but
            // never rendered/played anything. A TextureView renders into the normal view hierarchy + we drive
            // playback with MediaPlayer directly, autoplaying + looping.
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { ctx ->
                    android.view.TextureView(ctx).apply {
                        val tv = this
                        // A TextureView STRETCHES the video to its bounds by default, squishing a 16:9 clip
                        // on a tall phone. Apply a transform that scales the video to FIT (letterbox) so its
                        // aspect ratio is preserved. Needs both the view size and the video size, so we call
                        // it once both are known (on prepared + on every size change).
                        fun applyAspect() {
                            val mp = player.value ?: return
                            val vw = mp.videoWidth; val vh = mp.videoHeight
                            val w = tv.width; val h = tv.height
                            if (vw <= 0 || vh <= 0 || w <= 0 || h <= 0) return
                            val scale = minOf(w.toFloat() / vw, h.toFloat() / vh)
                            // Correct the default stretch (view/video) back to a uniform `scale`, pivot center.
                            val m = android.graphics.Matrix()
                            m.setScale(scale * vw / w, scale * vh / h, w / 2f, h / 2f)
                            tv.setTransform(m)
                            tv.invalidate()
                        }
                        surfaceTextureListener = object : android.view.TextureView.SurfaceTextureListener {
                            override fun onSurfaceTextureAvailable(st: android.graphics.SurfaceTexture, w: Int, h: Int) {
                                val mp = android.media.MediaPlayer()
                                runCatching {
                                    mp.setDataSource(f.absolutePath)
                                    mp.setSurface(android.view.Surface(st))
                                    mp.isLooping = true
                                    mp.setOnPreparedListener {
                                        // Mirrors the `audible` effect above — a force-muted tile
                                        // (a story under a song) must not make noise for the frame
                                        // between prepare and that effect running.
                                        val vol = if ((soundOverride ?: (profile.videoSoundOn && !forceMuted)) &&
                                            !com.blaineam.haven.core.CallManager.callInProgress) 1f else 0f
                                        it.setVolume(vol, vol)
                                        it.start()   // autoplay (iOS parity)
                                        applyAspect()   // video dimensions are known now → fix the squish
                                        android.util.Log.i("VideoTile", "playing ref=$ref ${it.videoWidth}x${it.videoHeight}")
                                    }
                                    // Some codecs report the real size only after the first frame decodes.
                                    mp.setOnVideoSizeChangedListener { _, _, _ -> applyAspect() }
                                    mp.setOnErrorListener { _, what, extra ->
                                        android.util.Log.e("VideoTile", "error what=$what extra=$extra ref=${ref.take(12)}")
                                        false
                                    }
                                    mp.prepareAsync()
                                    player.value = mp
                                }.onFailure {
                                    android.util.Log.e("VideoTile", "setup failed ref=${ref.take(12)}", it)
                                    runCatching { mp.release() }
                                }
                            }
                            override fun onSurfaceTextureSizeChanged(st: android.graphics.SurfaceTexture, w: Int, h: Int) { applyAspect() }
                            override fun onSurfaceTextureDestroyed(st: android.graphics.SurfaceTexture): Boolean {
                                runCatching { player.value?.release() }; player.value = null; return true
                            }
                            override fun onSurfaceTextureUpdated(st: android.graphics.SurfaceTexture) {}
                        }
                    }
                },
            )
            // No toggle on a force-muted clip: the song IS the audio the author chose, and a sound
            // button that can't produce sound is worse than no button. (This is the Android answer
            // to the Apple bug where tapping a muted story video silenced the song.)
            if (!forceMuted) {
                Box(
                    Modifier.align(Alignment.BottomEnd).padding(8.dp).size(34.dp).clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.45f))
                        .clickable { onToggleSound?.invoke() ?: run { profile.videoSoundOn = !profile.videoSoundOn } },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (soundOn) Icons.AutoMirrored.Filled.VolumeUp else Icons.AutoMirrored.Filled.VolumeOff,
                        stringResource(R.string.circle_toggle_sound_cd), tint = Color.White, modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

private val QUICK_EMOJI = listOf("❤️", "😂", "🔥", "👍", "🎉", "😮")

/** The one-tap reactions offered on every card, next to the chips (iOS EmojiStore.frequent(3)). */
private val QUICK_REACT = listOf("❤️", "😂", "🎉")

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun PostCard(
    item: FeedItemFfi,
    circleId: String = DEFAULT_CIRCLE,
    reports: List<uniffi.haven_ffi.ReportFfi> = emptyList(),
    // The feed passes true for the ONE centred card; single-post screens default to no autoplay.
    videoActive: Boolean = false,
    // A comment this card was opened FOR (a deep link about a reaction or reply on it) — tinted so
    // the thing the notification announced is findable. iOS `PostCard.highlightCommentId`.
    highlightCommentId: String? = null,
) {
    val context = LocalContext.current
    // Encoding a comment attachment must leave the main thread — see MediaProcessing.
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    var postMenu by remember(item.id) { mutableStateOf(false) }
    var showReport by remember(item.id) { mutableStateOf(false) }
    var commentDraft by remember(item.id) { mutableStateOf("") }
    var showPicker by remember(item.id) { mutableStateOf(false) }
    var showEdit by remember(item.id) { mutableStateOf(false) }
    var whoReacted by remember(item.id) { mutableStateOf<uniffi.haven_ffi.ReactionFfi?>(null) }
    var viewerStart by remember(item.id) { mutableStateOf<Int?>(null) }
    var commentPicker by remember(item.id) { mutableStateOf<String?>(null) }   // comment id being reacted to
    // Staged reply attachments (iOS `commentMedia`) — photos/videos via the picker, voice via the recorder.
    val commentMedia = remember(item.id) { androidx.compose.runtime.mutableStateListOf<String>() }
    var commentAttachMenu by remember(item.id) { mutableStateOf(false) }
    var showCommentGif by remember(item.id) { mutableStateOf(false) }
    var showCommentRecorder by remember(item.id) { mutableStateOf(false) }
    var commentViewer by remember(item.id) { mutableStateOf<Pair<String, String>?>(null) }   // (circle, ref) being viewed
    // Same store-under-the-circle's-key flow as the post composer's picker.
    val commentPickerLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.PickMultipleVisualMedia(4)) { uris ->
        // Off-main for the same reason as the post composer's picker — see MediaProcessing.
        scope.launch {
            uris.forEach { uri ->
                val refs = com.blaineam.haven.core.MediaProcessing.processing {
                    if (com.blaineam.haven.core.isVideoUri(context, uri)) {
                        LocalMedia.prepareVideo(context, uri, circleId,
                            maxSeconds = com.blaineam.haven.core.PlusPolicy.videoLimitSeconds(com.blaineam.haven.core.Entitlement.tier),
                            onProgress = com.blaineam.haven.core.MediaProcessing::report).mediaRefs
                    } else {
                        loadAndDownscale(context, uri)?.let { listOf(LocalMedia.store(circleId, it)) }
                            ?: emptyList()
                    }
                }
                commentMedia.addAll(refs)
            }
        }
    }
    viewerStart?.let { start ->
        FullScreenOverlay(onDismiss = { viewerStart = null }) {
            MediaViewer(
                circleId,
                com.blaineam.haven.core.MediaVariants.displayRefs(
                    item.media.filter { !com.blaineam.haven.core.LocationShare.isLocation(it) }
                ),
                start,
                // The viewer keeps THIS post's song playing — MusicChip below stays composed under
                // the overlay, so there is a song to keep rather than one to restart.
                music = item.music,
                authorMutedVideo = item.muteVideo,
            ) { viewerStart = null }
        }
    }

    whoReacted?.let { r ->
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { whoReacted = null }, containerColor = HavenTheme.card,
            title = { ReactionLabel(circleId, r.emoji, r.count, 20.sp, HavenTheme.textPrimary) },
            text = {
                Column {
                    r.authors.forEach { a ->
                        Text(if (a.startsWith(HavenNet.nodeIdHex.take(8))) stringResource(R.string.circle_you_label) else HavenNet.displayName(a.take(8)),
                            color = HavenTheme.textPrimary, fontSize = 14.sp, modifier = Modifier.padding(vertical = 2.dp))
                    }
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { whoReacted = null }) { Text(stringResource(R.string.common_done), color = HavenTheme.pink) } },
        )
    }

    Column(Modifier.fillMaxWidth().havenCard().padding(16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            val youLabel = stringResource(R.string.circle_you_label)
            HavenAvatar(item.authorShort, if (item.isMe) youLabel else HavenNet.displayName(item.authorShort),
                34.dp, isMe = item.isMe)
            Spacer(Modifier.size(10.dp))
            Text(
                if (item.isMe) youLabel else HavenNet.displayName(item.authorShort),
                color = HavenTheme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
            )
            Spacer(Modifier.weight(1f))
            Text(
                relativeTime(item.createdAt, context) + if (item.edited) stringResource(R.string.circle_edited_suffix) else "",
                color = HavenTheme.textSecondary, fontSize = 12.sp,
            )
            // Upload state for your OWN media posts, shown whenever the circle has a relay to back up
            // to: ↑ while the blob is still uploading, ✓ once every blob is confirmed on a relay
            // SOMEONE ELSE can read. This is the "did my story actually reach a relay?" signal — so the
            // author keeps Haven open a moment until it lands instead of assuming it broke.
            //
            // "Backed up" must mean a relay someone else can read. Writing to our own in-process relay
            // is a local file copy that cannot fail, so counting it showed a confident tick on every
            // post while friends could fetch none of them — the single biggest reason a delivery
            // failure stayed invisible for hours. Landing ONLY on our own relay is neither an error nor
            // safety, so it gets its own state rather than being folded into either. iOS parity
            // (MediaBackupLedger.hasAnyRemote + the FeedView indicator).
            run {
                val blobs = item.media.filter { !com.blaineam.haven.core.LocalMedia.isSynthetic(it) }
                if (item.isMe && !item.unsent && blobs.isNotEmpty() && HavenNet.circleHasRelay(circleId)) {
                    var tick by remember(item.id) { mutableStateOf(0) }
                    val ownRelay = remember(tick, item.id) { HavenNet.ownHostedRelayHex() }
                    val backed = remember(tick, item.id) {
                        blobs.all { HavenNet.isMediaBackedUpRemote(it, ownRelay) }
                    }
                    // Reached OUR relay and nowhere else: not an error, not safe either. Says so.
                    val localOnly = remember(tick, item.id) {
                        !backed && blobs.all { HavenNet.isMediaBackedUpAny(it) }
                    }
                    LaunchedEffect(item.id, backed) {
                        while (!backed) { kotlinx.coroutines.delay(2000); tick++ }
                    }
                    val icon = when {
                        backed -> androidx.compose.material.icons.Icons.Filled.CheckCircle
                        localOnly -> androidx.compose.material.icons.Icons.Filled.Warning
                        else -> androidx.compose.material.icons.Icons.Filled.ArrowCircleUp
                    }
                    val label = when {
                        backed -> stringResource(R.string.circle_backed_up_relay)
                        localOnly -> stringResource(R.string.circle_local_relay_only)
                        else -> stringResource(R.string.circle_uploading_to_relay)
                    }
                    // Tap for the full answer — WHICH relays hold it, and how many attachments each
                    // has. The glyph alone says yes/no, which is exactly what was not enough the day
                    // it said yes and nobody could fetch anything. Apple parity (BackupDetailView).
                    var showBackupDetail by remember(item.id) { mutableStateOf(false) }
                    Icon(
                        icon, label,
                        tint = when {
                            backed -> HavenTheme.pink
                            localOnly -> HavenTheme.warn
                            else -> HavenTheme.textSecondary
                        },
                        // Padded well past the 16dp glyph: this sits inches from the ⋯ menu.
                        modifier = Modifier.padding(start = 6.dp).size(16.dp)
                            .clickable { showBackupDetail = true },
                    )
                    if (showBackupDetail) {
                        BackupDetailSheet(blobs, circleId) { showBackupDetail = false }
                    }
                }
            }
            Box {
                Icon(androidx.compose.material.icons.Icons.Filled.MoreVert, stringResource(R.string.circle_more_cd),
                    tint = HavenTheme.textSecondary,
                    modifier = Modifier.padding(start = 4.dp).size(20.dp).clickable { postMenu = true })
                DropdownMenu(expanded = postMenu, onDismissRequest = { postMenu = false },
                    modifier = Modifier.background(HavenTheme.card)) {
                    // No link for an unsent post (nothing to land on), a story (gone by the time
                    // anyone taps), or a DM — a dm: circle id is literally both members' node ids,
                    // so the link would leak the pair to whoever you sent it to, and no one outside
                    // the DM could ever open it anyway.
                    val shareUrl = if (item.unsent || item.story || circleId.startsWith("dm:")) null
                                   else com.blaineam.haven.core.DeepLink.postUrl(circleId, item.id)
                    shareUrl?.let { url ->
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.circle_share_post), color = HavenTheme.textPrimary) },
                            onClick = { postMenu = false; sharePost(context, url) },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.circle_copy_link), color = HavenTheme.textPrimary) },
                            onClick = { postMenu = false; copyPostLink(context, url) },
                        )
                    }
                    // Own-post actions live here, not in the card body — the body is for reacting and
                    // replying now (iOS keeps Edit/Unsend in this same ellipsis menu).
                    if (item.isMe) {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.common_edit), color = HavenTheme.textPrimary) },
                            onClick = { postMenu = false; showEdit = true },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.common_delete), color = Color(0xFFF87171)) },
                            onClick = { postMenu = false; HavenNet.unsendPost(circleId, item.id) },
                        )
                    }
                    // Keep the post's photos/videos on THIS device so no cleanup (orphan sweep, age/size
                    // limit, or the Manage-media screen) ever removes their bytes. Pins every real media
                    // ref on the post at once — the discoverable home for the per-image long-press
                    // "Keep on this device" the storage screen advertises. Parity with iOS.
                    val keepRefs = item.media.filter { !com.blaineam.haven.core.LocalMedia.isSynthetic(it) }
                    if (keepRefs.isNotEmpty()) {
                        val anyPinned = keepRefs.any { com.blaineam.haven.core.PinnedMediaStore.refs.contains(it) }
                        DropdownMenuItem(
                            text = { Text(if (anyPinned) stringResource(R.string.circle_stop_keep_on_device) else stringResource(R.string.circle_keep_on_device), color = HavenTheme.textPrimary) },
                            onClick = { postMenu = false; com.blaineam.haven.core.PinnedMediaStore.togglePin(keepRefs) },
                        )
                    }
                    val hidden = com.blaineam.haven.core.HiddenStore.isHidden(item.id)
                    DropdownMenuItem(
                        text = { Text(if (hidden) stringResource(R.string.circle_unhide_post) else stringResource(R.string.circle_hide_post), color = HavenTheme.textPrimary) },
                        onClick = {
                            if (hidden) com.blaineam.haven.core.HiddenStore.unhide(item.id)
                            else com.blaineam.haven.core.HiddenStore.hide(item.id)
                            postMenu = false
                        },
                    )
                    // Reply to the AUTHOR privately: open (or reuse) the DM with them and STAGE a
                    // draft referencing this post, unsent — referencing a post is the start of a
                    // message, not one, so the link goes in the composer and the words stay yours.
                    // Never on your own post — that would DM yourself — and only when the author
                    // resolves to a contact, since you can't DM someone you don't hold.
                    if (!item.isMe) {
                        val authorHex = remember(item.authorShort, HavenNet.feedVersion.value) {
                            HavenNet.idHexFor(item.authorShort)
                        }
                        if (authorHex != null) {
                            val authorName = HavenNet.displayName(item.authorShort)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.circle_message_author, authorName), color = HavenTheme.textPrimary) },
                                onClick = {
                                    postMenu = false
                                    // Staging sets DmDrafts.openThread, which RootScreen watches to
                                    // switch to the Messages tab and MessagesScreen to open the
                                    // thread. NOT setActiveCircle — that points the CIRCLE selector
                                    // at a dm: id and lands you in the feed layout, not the chat.
                                    HavenNet.messageAuthor(item.authorShort, circleId, item.id)
                                },
                            )
                        }
                    }
                    if (!item.isMe) DropdownMenuItem(
                        text = { Text(stringResource(R.string.circle_report_action), color = Color(0xFFF87171)) },
                        onClick = { postMenu = false; showReport = true },
                    )
                }
            }
        }
        // Another member reported this post → surface the circle's shared moderation signal with
        // per-viewer actions (hide / remove from circle / block). The reporter themselves never
        // sees it — reporting hid the post for them. (Parity with iOS ReportedBanner.)
        if (!item.isMe && reports.isNotEmpty()) {
            Spacer(Modifier.height(8.dp))
            ReportedBanner(item, circleId, HavenNet.displayName(item.authorShort), reports)
        }
        if (showReport) {
            ReportSheet(item, circleId, HavenNet.displayName(item.authorShort)) { showReport = false }
        }
        // An unsent post shows a placeholder and hides ALL affordances (media, reactions,
        // react/comment bar, composer) — parity with iOS, which renders "Message unsent" and
        // strips the interaction controls. Keep the author + timestamp row above.
        if (item.unsent) {
            Spacer(Modifier.height(8.dp))
            Text(stringResource(R.string.circle_message_unsent), color = HavenTheme.textSecondary, fontSize = 14.sp,
                fontStyle = androidx.compose.ui.text.font.FontStyle.Italic)
            return@Column
        }
        if (item.body.isNotBlank()) {
            Spacer(Modifier.height(10.dp))
            // The preview card below already names the destination, so the previewed url is dropped
            // from the copy rather than repeated next to it — a shared post link is long enough to
            // swamp the sentence around it. Only the FIRST url: a second link gets no card of its
            // own, so stripping it would lose it. A post that was only a link becomes just its card.
            val klipyCard = remember(item.body) { com.blaineam.haven.core.KlipyLink.parse(item.body) }
            if (klipyCard != null) {
                // A post that is exactly one Klipy link: the Klipy card, never a link-preview fetch.
                KlipyCard(klipyCard)
            } else {
                val shown = remember(item.body) { bodyWithoutPreviewedUrl(item.body) }
                if (shown.isNotBlank()) LinkedText(shown, color = HavenTheme.textPrimary, fontSize = 15.sp, circleId = circleId)
                LinkPreviewCard(item.body, Modifier.padding(top = if (shown.isNotBlank()) 10.dp else 0.dp))
            }
        }

        // Location pins render as a tap-to-open-Maps chip; photos/videos as a gallery.
        item.media.filter { com.blaineam.haven.core.LocationShare.isLocation(it) }.forEach { ref ->
            Spacer(Modifier.height(10.dp))
            LocationChip(ref)
        }
        // Drop location pins + synthetic poster/orig markers; hide original companions (iOS displayRefs).
        val mediaRefs = com.blaineam.haven.core.MediaVariants.displayRefs(
            item.media.filter { !com.blaineam.haven.core.LocationShare.isLocation(it) }
        )
        if (mediaRefs.isNotEmpty()) {
            Spacer(Modifier.height(10.dp))
            // A card whose viewer is open stops autoplaying underneath it — one decode, not two.
            // The post context rides down to any tile that discovers its bytes are missing, so it can
            // offer "Ask for it back" without every layer in between having to carry a post id.
            androidx.compose.runtime.CompositionLocalProvider(
                LocalPostMediaContext provides PostMediaContext(circleId, item.id, item.authorShort, item.isMe)
            ) {
                // Super data saver: never autoplay video in the feed (tap-to-play only).
                val dataSaverContext = androidx.compose.ui.platform.LocalContext.current
                val dataSaver = runCatching {
                    com.blaineam.haven.core.ProfileStore.get(dataSaverContext).dataSaverActive
                }.getOrDefault(false)
                MediaGallery(
                    circleId,
                    mediaRefs,
                    videoActive = videoActive && viewerStart == null && !dataSaver,
                    // A SONG OWNS THE POST'S AUDIO. The clip still plays — muted — and the chip is
                    // what you hear, which is how Apple treats it and how Stories here already did
                    // (Stories.kt passes exactly this). The feed did not, so a post with a song
                    // played both at once.
                    forceMuted = item.music != null || item.muteVideo,
                ) { viewerStart = it }
            }
        }

        if (item.isMe) HeldPostNotice(item.id)

        // Attached song — artwork + 30s preview playback, resolved via iTunes Search.
        item.music?.let { m ->
            Spacer(Modifier.height(10.dp))
            // Same centred flag the clip uses: one post is active, and its song and its video are
            // the same post's audio.
            MusicChip(m, autoPlay = videoActive)
        }

        // Reactions row (iOS `reactionsRow`): existing chips — tap toggles YOURS, long-press shows who
        // — then the one-tap quick reacts and a picker for anything else. The old "React" / "Comment"
        // text links made every reaction cost two taps and hid the reply behind a third.
        Spacer(Modifier.height(10.dp))
        Row(verticalAlignment = Alignment.CenterVertically) {
            item.reactions.forEach { r ->
                val mine = r.mine
                Box(
                    Modifier.padding(end = 6.dp).clip(RoundedCornerShape(20.dp))
                        .background(if (mine) HavenTheme.pink.copy(alpha = 0.25f) else HavenTheme.background)
                        .combinedClickable(
                            onClick = {
                                if (mine) HavenNet.unreact(circleId, item.id, r.emoji)
                                else HavenNet.react(circleId, item.id, r.emoji)
                            },
                            onLongClick = { whoReacted = r },
                        )
                        .padding(horizontal = 10.dp, vertical = 5.dp),
                ) {
                    ReactionLabel(circleId, r.emoji, r.count, 13.sp,
                        if (mine) HavenTheme.pink else HavenTheme.textPrimary)
                }
            }
            Spacer(Modifier.weight(1f))
            QUICK_REACT.forEach { e ->
                Box(Modifier.clip(CircleShape).clickable { HavenNet.react(circleId, item.id, e) }.padding(5.dp)) {
                    Text(e, fontSize = 19.sp)
                }
            }
            Box(Modifier.clip(CircleShape).clickable { showPicker = !showPicker }.padding(5.dp)) {
                Icon(Icons.Filled.AddReaction, stringResource(R.string.circle_more_reactions_cd), tint = HavenTheme.textSecondary,
                    modifier = Modifier.size(20.dp))
            }
        }
        // The full editor (text + attachments + song + location), not the old inline text field —
        // which could change a caption and nothing else. Presented as an overlay so its media
        // picker exists only while it is open, rather than one launcher per card in the feed.
        if (showEdit) {
            FullScreenOverlay(onDismiss = { showEdit = false }) {
                EditPostSheet(item = item, circleId = circleId, onDismiss = { showEdit = false })
            }
        }
        if (showPicker) {
            Spacer(Modifier.height(6.dp))
            EmojiPickerPanel(QUICK_EMOJI, onPick = { e ->
                HavenNet.react(circleId, item.id, e); showPicker = false
            }, circleId = circleId, onGif = { bytes ->
                com.blaineam.haven.core.EmojiLibrary.reactWithGif(circleId, item.id, bytes); showPicker = false
            })
        }

        // Comments.
        if (item.comments.isNotEmpty()) {
            Spacer(Modifier.height(8.dp))
            item.comments.forEach { c ->
                val linkedTo = c.id == highlightCommentId
                Column(
                    if (linkedTo) {
                        Modifier.padding(vertical = 2.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .background(HavenTheme.pink.copy(alpha = 0.12f))
                            .padding(6.dp)
                    } else Modifier.padding(vertical = 2.dp)
                ) {
                    // Tap-and-hold a comment to react to it (parity with iOS).
                    Row(Modifier.combinedClickable(onClick = {},
                        onLongClick = { commentPicker = if (commentPicker == c.id) null else c.id })) {
                        Text(if (c.isMe) stringResource(R.string.circle_you_colon) else stringResource(R.string.circle_author_colon_format, HavenNet.displayName(c.authorShort)),
                            color = HavenTheme.pink, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                        LinkedText(c.body, color = HavenTheme.textPrimary, fontSize = 13.sp, circleId = circleId,
                            modifier = Modifier.weight(1f, fill = false))
                        if (c.isMe) CommentOptions { HavenNet.unsendPost(circleId, c.id) }
                    }
                    // A reply's own attachments (iOS `commentMediaRow`): voice notes play inline, a
                    // photo/video opens the full-screen viewer.
                    if (!c.unsent && c.media.isNotEmpty()) {
                        Row(Modifier.padding(start = 4.dp, top = 3.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            c.media.forEach { ref ->
                                if (LocalMedia.isAudio(ref)) AudioPlayerPill(circleId, ref)
                                else MediaThumb(circleId, ref, Modifier.size(56.dp)) { commentViewer = circleId to ref }
                            }
                        }
                    }
                    if (c.reactions.isNotEmpty()) {
                        Row(Modifier.padding(start = 4.dp, top = 2.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            c.reactions.forEach { r ->
                                Box(Modifier.clip(RoundedCornerShape(16.dp))
                                    .background(if (r.mine) HavenTheme.pink.copy(alpha = 0.25f) else HavenTheme.background)
                                    .clickable {
                                        if (r.mine) HavenNet.unreact(circleId, c.id, r.emoji) else HavenNet.react(circleId, c.id, r.emoji)
                                    }.padding(horizontal = 8.dp, vertical = 3.dp)) {
                                    ReactionLabel(circleId, r.emoji, r.count, 12.sp, HavenTheme.textPrimary)
                                }
                            }
                        }
                    }
                    if (commentPicker == c.id) {
                        EmojiPickerPanel(QUICK_EMOJI, onPick = { e ->
                            HavenNet.react(circleId, c.id, e); commentPicker = null
                        }, modifier = Modifier.padding(top = 2.dp), circleId = circleId, onGif = { bytes ->
                            com.blaineam.haven.core.EmojiLibrary.reactWithGif(circleId, c.id, bytes); commentPicker = null
                        })
                    }
                }
            }
        }
        // The reply composer is ALWAYS on the card (iOS `commentField`) — replying was previously
        // invisible behind a "Comment" link, so nobody found it.
        Spacer(Modifier.height(8.dp))
        // Staged reply attachments, each removable (iOS `commentAttachChip`).
        if (commentMedia.isNotEmpty()) {
            androidx.compose.foundation.lazy.LazyRow(
                Modifier.fillMaxWidth().padding(bottom = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                items(commentMedia.size) { i ->
                    val ref = commentMedia[i]
                    Box {
                        when {
                            LocalMedia.isAudio(ref) ->
                                Box(Modifier.size(44.dp).clip(RoundedCornerShape(8.dp)).background(HavenTheme.card),
                                    contentAlignment = Alignment.Center) {
                                    Icon(Icons.Filled.Mic, stringResource(R.string.circle_audio_reply_cd), tint = HavenTheme.pink, modifier = Modifier.size(20.dp))
                                }
                            LocalMedia.isVideo(ref) ->
                                Box(Modifier.size(44.dp).clip(RoundedCornerShape(8.dp)).background(HavenTheme.card),
                                    contentAlignment = Alignment.Center) {
                                    Icon(Icons.Filled.Videocam, stringResource(R.string.circle_video_label), tint = HavenTheme.textPrimary, modifier = Modifier.size(20.dp))
                                }
                            else -> MediaImage(circleId, ref, Modifier.size(44.dp).clip(RoundedCornerShape(8.dp)),
                                contentScale = ContentScale.Crop)
                        }
                        // White-on-black-scrim over the thumb — not a theme surface.
                        Text("✕", color = Color.White, fontSize = 11.sp,
                            modifier = Modifier.align(Alignment.TopEnd).padding(2.dp).clip(CircleShape)
                                .background(Color.Black.copy(alpha = 0.6f)).clickable { commentMedia.remove(ref) }
                                .padding(horizontal = 5.dp, vertical = 1.dp))
                    }
                }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            // Attach affordance (iOS parity: paperclip → photo/video | audio). Same picker + recorder
            // the post composer and DM thread already use, so a reply's media rides the identical
            // store → seal → relay-backup path.
            Box {
                Icon(Icons.Filled.AttachFile, stringResource(R.string.circle_attach_to_reply_cd), tint = HavenTheme.textSecondary,
                    modifier = Modifier.size(22.dp).clip(CircleShape).clickable { commentAttachMenu = true })
                DropdownMenu(expanded = commentAttachMenu, onDismissRequest = { commentAttachMenu = false },
                    modifier = Modifier.background(HavenTheme.card)) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.circle_photo_or_video), color = HavenTheme.textPrimary) },
                        onClick = {
                            commentAttachMenu = false
                            commentPickerLauncher.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                        },
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.circle_audio_reply_cd), color = HavenTheme.textPrimary) },
                        onClick = { commentAttachMenu = false; showCommentRecorder = true },
                    )
                    if (com.blaineam.haven.core.Entitlement.offersGifSearch) DropdownMenuItem(
                        text = { Text(stringResource(R.string.klipy_picker_button), color = HavenTheme.textPrimary) },
                        onClick = { commentAttachMenu = false; showCommentGif = true },
                        modifier = Modifier.testTag("klipy:pickerButton"),
                    )
                }
            }
            Spacer(Modifier.size(4.dp))
            // Replies are read by the whole circle, not just the author — the placeholder says so.
            // Names the circle when it fits; a long name falls back to the plain "Reply to everyone…".
            val replyAudience = remember(circleId) { HavenNet.circleName(circleId) }
            val stageCommentImage = rememberImageStager(circleId) { commentMedia.add(it) }
            Column(Modifier.weight(1f)) {
                EmojiSuggestionStrip(circleId, commentDraft) { commentDraft = it }
                OutlinedTextField(
                    value = commentDraft, onValueChange = { commentDraft = it },
                    placeholder = { Text(replyPlaceholder(replyAudience), fontSize = 13.sp, maxLines = 1) },
                    modifier = Modifier.fillMaxWidth().keyboardImageReceiver(context, stageCommentImage),
                    shape = RoundedCornerShape(18.dp), maxLines = 5,
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedBorderColor = HavenTheme.pink, cursorColor = HavenTheme.pink),
                )
            }
            Spacer(Modifier.size(6.dp))
            // A media-only reply is valid, so an attachment alone arms Send.
            val canSend = commentDraft.isNotBlank() || commentMedia.isNotEmpty()
            Box(
                Modifier.size(34.dp).clip(CircleShape).clickable(enabled = canSend) {
                    HavenNet.comment(circleId, item.id, commentDraft.trim(), commentMedia.toList())
                    commentDraft = ""; commentMedia.clear()
                },
                contentAlignment = Alignment.Center,
            ) {
                Icon(Icons.Filled.ArrowCircleUp, stringResource(R.string.circle_send_reply_cd),
                    tint = if (canSend) HavenTheme.pink else HavenTheme.textSecondary,
                    modifier = Modifier.size(28.dp))
            }
        }
    }
    KlipySearchEntry(showCommentGif, circleId, onRef = { commentMedia.add(it) }, onDismiss = { showCommentGif = false })
    if (showCommentRecorder) {
        VoiceRecorderDialog(
            circleId = circleId,
            onDone = { ref -> commentMedia.add(ref); showCommentRecorder = false },
            onDismiss = { showCommentRecorder = false },
        )
    }
    commentViewer?.let { (cid, ref) ->
        FullScreenOverlay(onDismiss = { commentViewer = null }) {
            MediaViewer(cid, listOf(ref), 0) { commentViewer = null }
        }
    }
}

/** Compact relative timestamp for the feed (now / 5m / 3h / 2d / 1w), like the iOS feed. */
private fun relativeTime(createdAtMs: kotlin.ULong, context: android.content.Context): String {
    val diff = System.currentTimeMillis() - createdAtMs.toLong()
    if (diff < 0) return context.getString(R.string.circle_time_now)
    val s = diff / 1000
    return when {
        s < 45 -> context.getString(R.string.circle_time_now)
        s < 3600 -> context.getString(R.string.circle_time_minutes, (s / 60).toInt())
        s < 86_400 -> context.getString(R.string.circle_time_hours, (s / 3600).toInt())
        s < 604_800 -> context.getString(R.string.circle_time_days, (s / 86_400).toInt())
        else -> context.getString(R.string.circle_time_weeks, (s / 604_800).toInt())
    }
}

/** The share sheet is the point: a post link only earns its keep once it can reach a friend's
 *  Messages/Signal/mail, on whichever platform they're on. (Same idiom as YouScreen's invite.) */
private fun sharePost(context: android.content.Context, url: String) {
    val send = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
        type = "text/plain"
        putExtra(android.content.Intent.EXTRA_TEXT, url)
    }
    context.startActivity(android.content.Intent.createChooser(send, context.getString(R.string.circle_share_post)))
}

private fun copyPostLink(context: android.content.Context, url: String) {
    com.blaineam.haven.core.SensitiveClip.copy(context, "haven post link", url)
    android.widget.Toast.makeText(context, context.getString(R.string.circle_link_copied), android.widget.Toast.LENGTH_SHORT).show()
}

/** Everything a feed read depends on — one value, so the conflated reader sees one change per bump. */
private data class FeedReadKey(
    val version: Int, val circle: String, val retentionDays: Int, val circleSettingsVersion: Int,
    val circlesVersion: Int, val blockedCount: Int, val showHidden: Boolean, val hiddenCount: Int,
)

/** The feed read (`engine.feed` decodes + re-opens every envelope in the circle) — OFF the main
 *  thread, and only ever one at a time (CircleScreen's conflated reader). */
private suspend fun readFeed(circle: String, showHiddenNow: Boolean): List<FeedItemFfi> =
    kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
        // Per-circle auto-delete override (falls back to the app-wide retention default).
        val raw = runCatching { HavenNet.engine.feed(circle, nowMs(), com.blaineam.haven.core.CircleSettings.retentionSecs(circle)) }.getOrDefault(emptyList())
        // Hide posts from blocked people and from anyone no longer in this circle (removed members),
        // so a removal actually clears their content even if a later sync re-ingests their old events.
        // null = the lookup failed (don't blank the feed); empty list = a genuine solo circle (hide
        // everyone else). My own posts always stay.
        val memberHexes: List<String>? = runCatching { HavenNet.membersOf(circle).map { it.idHex } }.getOrNull()
        raw.filter { fi ->
            val allowedAuthor = when {
                fi.isMe -> true
                HavenNet.blocked.any { it.startsWith(fi.authorShort) } -> false
                memberHexes == null -> true   // membership lookup failed — don't hide everything
                else -> memberHexes.any { it.startsWith(fi.authorShort) }
            }
            // Personal per-post hide (reversible via the "show hidden" toggle).
            allowedAuthor && (showHiddenNow || !com.blaineam.haven.core.HiddenStore.isHidden(fi.id))
        }
    }

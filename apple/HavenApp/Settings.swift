import SwiftUI
import MillerKit
import Photos
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// User preferences (on-device only).
@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    /// Default for saving media YOU create in-app to Photos (per-circle overrides in CircleSettingsStore).
    @Published var saveToPhotos: Bool { didSet { d.set(saveToPhotos, forKey: kSave); stamp(kSave) } }
    /// Default for saving media OTHERS send you to Photos.
    @Published var saveOthersToPhotos: Bool { didSet { d.set(saveOthersToPhotos, forKey: kSaveOthers); stamp(kSaveOthers) } }
    @Published var autoOptimize: Bool { didSet { d.set(autoOptimize, forKey: kOpt); stamp(kOpt) } }
    /// Super data saver — DEVICE-LOCAL. When on, the feed and Places load poster stills only,
    /// never autoplay video or attached music, and only download a video after an explicit tap.
    /// "Show original" in a post's menu downloads the uncompressed companion if the author sent one.
    /// Not synced: data saver is about *this* device's radio and storage, not the account.
    @Published var superDataSaver: Bool { didSet { d.set(superDataSaver, forKey: kDataSaver) } }

    /// The data-saver state the FEED and media layers should actually obey.
    ///
    /// `superDataSaver` above is the manual switch; this ORs it with what the network is doing. When
    /// the path is metered, in Low Data Mode, or on a satellite bearer, the core's policy table says
    /// media may not be fetched without an explicit tap (`docs/SATELLITE-DESIGN.md` §5) — and that
    /// has to bind whether or not the user ever found the switch. Read this, never `superDataSaver`,
    /// at any call site deciding whether to pull bytes.
    var dataSaverActive: Bool {
        superDataSaver || LowDataMonitor.shared.mediaNeedsExplicitTap
    }
    #if os(macOS)
    /// Hold a power assertion while hosting a relay so the Mac doesn't sleep out from under the
    /// circle (Power Nap can't keep third-party sockets alive). DEVICE-LOCAL, default ON.
    @Published var keepAwakeWhileHosting: Bool {
        didSet {
            d.set(keepAwakeWhileHosting, forKey: kKeepAwake)
            RelayHost.shared.updateSleepAssertion()
        }
    }
    #endif
    /// When composing, also upload the uncompressed original beside the optimized copy.
    /// Independent of `autoOptimize`: optimize still produces the small playable version; this
    /// just keeps the camera original available via "Show original" for recipients who want it.
    /// DEVICE-LOCAL (a preference about what *this* device is willing to upload).
    @Published var sendOriginal: Bool { didSet { d.set(sendOriginal, forKey: kSendOriginal) } }
    /// How much detail banners may show. DEVICE-LOCAL and mirrored into the App Group so the
    /// Notification Service Extension can honor it on the lock screen without opening the app.
    /// Combined with iOS Show Previews (system setting) — whichever is stricter wins.
    @Published var notificationDetail: SharedNotificationPrivacy.Detail {
        didSet { SharedNotificationPrivacy.detail = notificationDetail }
    }
    /// Offer your Haven conversations in the system share sheet's suggestion row (iOS), the way
    /// Messages and Signal do. DEVICE-LOCAL and default ON, but genuinely optional: turning it on
    /// means iOS keeps the conversation's name and avatar in its on-device suggestions store so it
    /// can draw that row before Haven is running. Nothing leaves the device, and nothing about the
    /// messages themselves is donated — but it is still a name outside Haven's own storage, so it
    /// gets a switch and turning it off erases what we donated.
    @Published var shareSuggestions: Bool {
        didSet {
            d.set(shareSuggestions, forKey: kShareSuggest)
            #if os(iOS)
            if shareSuggestions { ShareSuggestions.donateRecent() } else { ShareSuggestions.forgetAll() }
            #endif
        }
    }
    /// Show conversations on CarPlay and let Siri read/send Haven messages (iOS). DEVICE-LOCAL, default
    /// ON. Turning it on mirrors a small, privacy-filtered slice of recent messages into the App Group
    /// for Siri's Intents extension (a separate process with no engine); turning it off deletes it.
    @Published var carPlayAndSiri: Bool {
        didSet {
            d.set(carPlayAndSiri, forKey: kCarPlay)
            #if os(iOS)
            CarPlayBridge.shared.settingChanged()
            #endif
        }
    }
    /// The voice Haven reads messages in on CarPlay: "" = match the system (best installed voice, or the
    /// user's assistive speech settings), else an `AVSpeechSynthesisVoice` identifier. DEVICE-LOCAL.
    @Published var carPlayVoiceId: String {
        didSet { d.set(carPlayVoiceId, forKey: kCarPlayVoice) }
    }
    /// Auto-delete posts older than this many days (0 = keep forever).
    @Published var retentionDays: Int { didSet { d.set(retentionDays, forKey: kRet); stamp(kRet) } }

    /// LAST-WRITER-WINS timestamps for the SYNCED settings, so two of your devices resolve a settings
    /// change by who changed it LAST rather than who synced last (the same ping-pong that hit profiles).
    /// Stamped only on a real LOCAL change (an `applyingRemote` flag suppresses sync-applied writes).
    private(set) var settingTs: [String: UInt64] = [:]
    private var applyingRemote = false
    private let kSettingTs = "haven.settingTs.v1"
    private func stamp(_ key: String) {
        guard !applyingRemote else { return }
        settingTs[key] = UInt64(Date().timeIntervalSince1970 * 1000)
        d.set(settingTs.mapValues { NSNumber(value: $0) }, forKey: kSettingTs)
        // A real LOCAL change to a SYNCED setting (the guard excludes sync-applied writes) reaches
        // the user's other devices in seconds via a debounced forced self-sync pass.
        FeedStore.shared.nudgeSelfSyncSoon()
    }
    func settingTimestamp(_ key: String) -> UInt64 { settingTs[key] ?? 0 }
    /// Apply a REMOTE synced setting only if it was changed more recently than our local one (LWW).
    @discardableResult func applyRemoteBool(_ key: String, _ value: Bool, ts: UInt64) -> Bool {
        guard ts > settingTimestamp(key) else { return false }
        applyingRemote = true
        switch key { case kSave: saveToPhotos = value; case kSaveOthers: saveOthersToPhotos = value; case kOpt: autoOptimize = value; default: break }
        applyingRemote = false
        settingTs[key] = ts; d.set(settingTs.mapValues { NSNumber(value: $0) }, forKey: kSettingTs)
        return true
    }
    @discardableResult func applyRemoteRetentionDays(_ value: Int, ts: UInt64) -> Bool {
        guard ts > settingTimestamp(kRet) else { return false }
        applyingRemote = true; retentionDays = value; applyingRemote = false
        settingTs[kRet] = ts; d.set(settingTs.mapValues { NSNumber(value: $0) }, forKey: kSettingTs)
        return true
    }
    // Public key accessors for the self-sync layer (keys are private).
    var tsKeySave: String { kSave }
    var tsKeySaveOthers: String { kSaveOthers }
    var tsKeyOpt: String { kOpt }
    var tsKeyRet: String { kRet }
    /// When auto-delete is on, keep MY OWN posts even after they'd age out for others (my archive).
    @Published var keepMyPosts: Bool { didSet { d.set(keepMyPosts, forKey: kKeepMine) } }
    /// Name the song playing in a video I post (Shazam) and show it as a credit chip. DEFAULT ON,
    /// with this as the opt-out: a short audio FINGERPRINT of the clip goes to Apple's Shazam
    /// service — never the video, never the post — and only for a video that carries no chosen song
    /// and is not muted. See `FeedStore.identifyAndAttachSong`.
    @Published var identifySongsInVideos: Bool { didSet { d.set(identifySongsInVideos, forKey: kIdentifySongs) } }
    /// Global mute — silences post music + video audio so you can browse quietly. DEVICE-LOCAL: it's
    /// seeded from this device's hardware silent switch (iOS) or defaults muted (macOS, which has no
    /// such switch), so it must never sync to your other devices — muting your Mac isn't muting your
    /// phone. Same rule as `videoSoundOn` below.
    @Published var silent: Bool {
        didSet { d.set(silent, forKey: kSilent); AudioCoordinator.shared.setSilent(silent) }
    }
    /// GLOBAL video-sound toggle. Tapping unmute/mute on ANY video flips this, and it persists — so a
    /// video stays unmuted across its own loops and as you scroll between videos (default muted, like
    /// every other social feed: you tap once to turn sound on for all of them).
    @Published var videoSoundOn: Bool { didSet { d.set(videoSoundOn, forKey: kVideoSound) } }
    /// LOCAL media cap — delete this device's cached blobs older than N days (0 = no age limit). The
    /// EVENT stays; the blob becomes a re-downloadable placeholder. DEVICE-LOCAL, default off. The
    /// client sibling of the relay's retention; pinned + composer-staged media are exempt.
    @Published var localMediaMaxDays: Int { didSet { d.set(localMediaMaxDays, forKey: kLocMaxDays); FeedStore.shared.enforceLocalLimits(force: true) } }
    /// LOCAL media cap — keep this device's cached blobs under this many GB (0 = no size limit).
    /// Oldest-first eviction until under cap; pinned blobs are never evicted. DEVICE-LOCAL, default off.
    @Published var localMediaMaxGB: Int { didSet { d.set(localMediaMaxGB, forKey: kLocMaxGB); FeedStore.shared.enforceLocalLimits(force: true) } }
    private let d = UserDefaults.standard
    private let kSave = "haven.saveToPhotos"
    private let kSaveOthers = "haven.saveOthersToPhotos"
    private let kOpt = "haven.autoOptimize"
    private let kDataSaver = "haven.superDataSaver"
    private let kSendOriginal = "haven.sendOriginal"
    private let kRet = "haven.retentionDays"
    private let kKeepMine = "haven.keepMyPosts"
    private let kIdentifySongs = "haven.identifySongsInVideos"
    private let kSilent = "haven.silent"
    private let kVideoSound = "haven.videoSoundOn"
    private let kLocMaxDays = "haven.localMediaMaxDays"
    private let kLocMaxGB = "haven.localMediaMaxGB"
    private let kKeepAwake = "haven.relay.keepAwake"
    private let kShareSuggest = "haven.shareSuggestions"
    private let kCarPlay = "haven.carPlayAndSiri"
    private let kCarPlayVoice = "haven.carPlayVoiceId"

    private init() {
        saveToPhotos = d.object(forKey: kSave) as? Bool ?? true   // default ON
        saveOthersToPhotos = d.object(forKey: kSaveOthers) as? Bool ?? false   // default OFF — only my own posts auto-save
        autoOptimize = d.object(forKey: kOpt) as? Bool ?? true
        superDataSaver = d.object(forKey: kDataSaver) as? Bool ?? false
        #if os(macOS)
        keepAwakeWhileHosting = d.object(forKey: kKeepAwake) as? Bool ?? true
        #endif
        sendOriginal = d.object(forKey: kSendOriginal) as? Bool ?? false
        notificationDetail = SharedNotificationPrivacy.detail
        shareSuggestions = d.object(forKey: kShareSuggest) as? Bool ?? true   // default ON
        carPlayAndSiri = d.object(forKey: kCarPlay) as? Bool ?? true          // default ON
        carPlayVoiceId = d.string(forKey: kCarPlayVoice) ?? ""                // default: match the system
        retentionDays = d.object(forKey: kRet) as? Int ?? 0       // default forever
        keepMyPosts = d.object(forKey: kKeepMine) as? Bool ?? true   // default: always keep my own archive
        identifySongsInVideos = d.object(forKey: kIdentifySongs) as? Bool ?? true   // default ON; the switch is the opt-out
        #if os(macOS)
        // No hardware silent switch to seed from, so there's no signal that the user wants sound:
        // start MUTED and let one explicit unmute stick (same precedent as videoSoundOn — quiet by
        // default, tap once to turn it on). Anything else means a Mac window can start singing at you.
        silent = d.object(forKey: kSilent) as? Bool ?? true
        #else
        silent = d.object(forKey: kSilent) as? Bool ?? false   // re-seeded from the silent switch on open
        #endif
        videoSoundOn = d.object(forKey: kVideoSound) as? Bool ?? false   // default muted; tap any video to unmute all
        localMediaMaxDays = d.object(forKey: kLocMaxDays) as? Int ?? 0    // default off (no age limit)
        localMediaMaxGB = d.object(forKey: kLocMaxGB) as? Int ?? 0        // default off (no size limit)
        settingTs = (d.dictionary(forKey: kSettingTs) as? [String: NSNumber])?.mapValues { $0.uint64Value } ?? [:]
    }

    /// Viewer retention in seconds (nil = forever).
    var retentionSecs: UInt64? { retentionDays <= 0 ? nil : UInt64(retentionDays) * 86_400 }
}

/// Saves Haven media into the user's Photos library, organized under a **Haven** folder with
/// **Shared** (media you created in-app) and **Received** (media others sent you) albums.
/// Library-selected media is never re-saved — it's already in Photos. We request read-write
/// access because creating the folder/albums needs it; honest privacy note: media saved here
/// leaves Haven's encrypted store for the user's own library, which may sync to iCloud Photos
/// — their choice, controlled by the toggle.
enum PhotoSaver {
    @MainActor
    static func saveIfEnabled(_ item: MediaItem, to album: HavenAlbumKind, circleId: String) {
        // Per circle: .shared = media you made; .received = media others sent you.
        let allowed = album == .shared
            ? CircleSettingsStore.shared.saveOwnToPhotos(circleId)
            : CircleSettingsStore.shared.saveOthersToPhotos(circleId)
        guard allowed else { return }
        save(item, to: album, file: MediaStore.shared.storagePath(for: item.id))
    }

    static func save(_ item: MediaItem, to album: HavenAlbumKind, file: URL? = nil) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited else { return }
            HavenPhotoAlbums.shared.collection(for: album) { collection in
                PHPhotoLibrary.shared().performChanges {
                    let creation: PHAssetChangeRequest?
                    if item.kind == .video, let url = item.videoURL {
                        creation = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
                    } else if item.kind == .image, let file, AnimatedMedia.isGIF(file) {
                        creation = AnimatedMedia.saveGIF(file)
                    } else if let img = item.image {
                        creation = PHAssetCreationRequest.creationRequestForAsset(from: img)
                    } else {
                        creation = nil
                    }
                    // Drop the new asset into the Haven album (if we have one — otherwise it
                    // still lands in the main library).
                    if let placeholder = creation?.placeholderForCreatedAsset,
                       let collection,
                       let albumChange = PHAssetCollectionChangeRequest(for: collection) {
                        albumChange.addAssets([placeholder] as NSArray)
                    }
                }
            }
        }
    }
}

/// Resign first responder app-wide (cross-platform) so a tap outside a focused field
/// dismisses the keyboard. Used on the You/Settings screens.
@MainActor func havenDismissKeyboard() {
    #if canImport(UIKit)
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    #else
    NSApp.keyWindow?.makeFirstResponder(nil)
    #endif
}

/// Shown only while Haven keeps how the history was before it suddenly got smaller (`HistoryCopy`).
struct EarlierHistorySection: View {
    @Binding var keptAt: Date?
    @Binding var result: LocalizedStringKey?
    @State private var working = false

    var body: some View {
        Section {
            if keptAt != nil {
                Button { bringBack() } label: {
                    HStack {
                        Label(working ? "Bringing it back…" : "Bring back earlier history", systemImage: "clock.arrow.circlepath")
                        Spacer()
                        if working { ProgressView() }
                    }
                }
                .disabled(working)
                Button(role: .destructive) {
                    Task { await FeedStore.shared.eraseHistoryCopy(); await read() }
                } label: { Label("Erase the kept copy", systemImage: "trash") }
                .disabled(working)
            }
            if let result { Text(result).foregroundStyle(.secondary).font(.caption) }
        } footer: {
            if let keptAt {
                Text("Your history here suddenly got smaller on \(keptAt.formatted(date: .long, time: .omitted)), so Haven kept how it was before. Bringing it back can also bring back things you deleted since. The copy is erased after 7 days.")
            }
        }
    }

    private func read() async { keptAt = await FeedStore.shared.historyCopyKeptAt() }
    private func bringBack() {
        working = true; result = nil
        Task {
            result = await FeedStore.shared.restoreHistoryCopy() ? "Your earlier history is back" : "The kept copy couldn't be used"
            await read()
            working = false
        }
    }
}

struct SettingsView: View {
    @State private var historyCopyAt: Date?
    @State private var historyCopyResult: LocalizedStringKey?
    @ObservedObject private var lowData = LowDataMonitor.shared
    let account: Account
    let accountStore: AccountStore
    var onReset: () -> Void
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var plus = PlusStore.shared
    @ObservedObject private var rescan = ShazamRescan.shared
    @ObservedObject private var pinnedStore = PinnedMediaStore.shared
    @State private var storageText = "…"
    @State private var cleaningMedia = false
    @State private var confirmingCleanup = false
    @State private var cleanupResult: String?
    @State private var showInstagramImport = false
    private var pinnedCount: Int { pinnedStore.count }

    /// Walk the media dir off the main actor and format the total (e.g. "1.2 GB · 340 files").
    /// "Clean up unused media", asked for by the person (past the warning when posts are missing here).
    private func cleanUpMedia() {
        guard !cleaningMedia else { return }
        cleaningMedia = true
        cleanupResult = nil
        Task {
            let r = await FeedStore.shared.cleanupUnusedMedia()
            cleanupResult = r.files == 0
                ? "Nothing to clean up"
                : "Freed \(ByteCountFormatter.string(fromByteCount: r.bytes, countStyle: .file)) · \(r.files) file\(r.files == 1 ? "" : "s")"
            await measureStorage()
            cleaningMedia = false
        }
    }

    private func measureStorage() async {
        // diskUsage is nonisolated file I/O; do not touch MediaStore.shared from the detached task.
        let usage = await Task.detached(priority: .utility) {
            MediaStore.diskUsageOnDisk()
        }.value
        let size = ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file)
        storageText = usage.files == 0 ? "None yet" : "\(size) · \(usage.files) file\(usage.files == 1 ? "" : "s")"
    }

    var body: some View {
        ZStack {
            HavenBackground()
                .contentShape(Rectangle())
                .onTapGesture { havenDismissKeyboard() }
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "lock.shield.fill").font(.title3).foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Your circle is private").font(.subheadline.weight(.semibold))
                            Text("Only your people can see what you share. No ads, no tracking — ever.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                AppearanceSection()
                MotionSection()
                KlipySection()
                Section {
                    Toggle("Save your posts to Photos", isOn: $settings.saveToPhotos)
                        .tint(HavenTheme.pink)
                    Toggle("Save others' posts to Photos", isOn: $settings.saveOthersToPhotos)
                        .tint(HavenTheme.pink)
                } header: { Text("Save to Photos — default") }
                footer: {
                    Text("Your media saves to **Haven ▸ Shared**; media sent to you saves to **Haven ▸ Received**.")
                }
                Section {
                    Toggle("Auto-optimize media", isOn: $settings.autoOptimize)
                        .accessibilityIdentifier("settings.autoOptimize")
                        .tint(HavenTheme.pink)
                    Toggle(isOn: Binding(
                        get: { settings.sendOriginal && plus.entitled },
                        set: { on in if !on || plus.entitled { settings.sendOriginal = on } else { plus.present(.quality) } }
                    )) {
                        HStack(spacing: 6) {
                            Text("Also send original")
                            if !plus.entitled { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityIdentifier("settings.sendOriginal")
                    .tint(HavenTheme.pink)
                    Toggle("Super data saver", isOn: $settings.superDataSaver)
                        .accessibilityIdentifier("settings.superDataSaver")
                        .tint(HavenTheme.pink)
                } footer: {
                    Text("Shares a smaller copy by default and always strips location.")
                }
                Section {
                    Picker("Low data mode", selection: $lowData.preference) {
                        ForEach(LowDataMonitor.Preference.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    if lowData.effective != .normal {
                        Label(lowData.statusDescription,
                              systemImage: lowData.isUltraConstrained
                                  ? "antenna.radiowaves.left.and.right"
                                  : "tortoise")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: { Text("Low data") }
                footer: {
                    Text(lowData.effective == .normal
                         ? lowData.statusDescription
                         : "On a metered or satellite link Haven sends text and holds everything else back. Photos and videos still go through when you tap them — you'll see what they cost first. Messages stay end-to-end encrypted with the same post-quantum protection either way.")
                }
                Section {
                    Button {
                        showInstagramImport = true
                    } label: {
                        Label("Import from Instagram", systemImage: "square.and.arrow.down.on.square")
                    }
                    .accessibilityIdentifier("settings.instagramImport")
                } header: { Text("Bring your posts over") }
                footer: {
                    Text("Walks you through asking Instagram for your export, then brings your posts, stories and reels into this circle with their original dates. Nobody is notified.")
                }
                Section {
                    Picker("Notification previews", selection: $settings.notificationDetail) {
                        ForEach(SharedNotificationPrivacy.Detail.allCases, id: \.self) { d in
                            Text(SharedNotificationPrivacy.label(d)).tag(d)
                        }
                    }
                    .tint(HavenTheme.pink)
                } header: { Text("Lock screen") }
                footer: {
                    Text(SharedNotificationPrivacy.footer(settings.notificationDetail)
                          + " Also follows iOS Settings → Notifications → Show Previews.")
                }
                #if os(iOS)
                Section {
                    Toggle("Suggest conversations", isOn: $settings.shareSuggestions)
                        .tint(HavenTheme.pink)
                } header: { Text("Share sheet") }
                footer: {
                    Text("Puts your recent Haven conversations in the row at the top of any app's share sheet, so a photo or link is two taps from being sent. iOS keeps the name and photo on this device to draw that row; turning this off erases them. Locked circles are never suggested.")
                }
                Section {
                    Toggle("CarPlay and Siri messages", isOn: $settings.carPlayAndSiri)
                        .tint(HavenTheme.pink)
                    if settings.carPlayAndSiri {
                        NavigationLink {
                            CarPlayVoicePickerView()
                        } label: {
                            HStack {
                                Text("Read-aloud voice", tableName: "Messaging")
                                Spacer()
                                Text(CarPlayVoicePickerView.summary(settings.carPlayVoiceId)).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("Car and Siri") }
                footer: {
                    Text("Lists your conversations on CarPlay and lets Siri read and send Haven messages by voice. Siri runs in a separate part of the app, so a few recent messages are kept in a protected file on this device while this is on; turning it off deletes it. Locked conversations show only \u{201C}Locked\u{201D}, and message text follows your lock-screen detail setting above.")
                }
                #endif
                Section {
                    Picker("Auto-delete old posts", selection: $settings.retentionDays) {
                        Text("Off").tag(0)
                        Text("After 1 week").tag(7)
                        Text("After 1 month").tag(30)
                        Text("After 3 months").tag(90)
                        Text("After 1 year").tag(365)
                    }
                    .tint(HavenTheme.pink)
                    if settings.retentionDays > 0 {
                        Toggle("Always keep my own posts", isOn: $settings.keepMyPosts)
                            .tint(HavenTheme.pink)
                            .onChange(of: settings.keepMyPosts) { _, on in FeedStore.shared.setKeepOwnPosts(on) }
                    }
                } header: { Text("Auto-delete — default") }
                footer: {
                    Text("Hides old posts from your feed only — never deletes anything for anyone else.")
                }
                Section {
                    Toggle("Name the song in my videos", isOn: $settings.identifySongsInVideos)
                        .accessibilityIdentifier("settings.identifySongs")
                        .tint(HavenTheme.pink)
                    Button {
                        ShazamRescan.shared.start()
                    } label: {
                        HStack {
                            Label("Rescan imported videos", systemImage: "shazam.logo")
                            Spacer()
                            if rescan.running { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(rescan.running || !settings.identifySongsInVideos)
                    if let p = rescan.progress {
                        Text(p).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("Song credits") }
                footer: {
                    Text("When you post a video with music in it, Haven asks Apple's Shazam service what's playing and shows it as a credit — the video keeps its own sound. Only a short audio fingerprint is sent, never the video or the post. It also names songs in your older videos when you play them, and Rescan checks every video of yours that has no song chip yet — imported reels included — one at a time, only when you ask.")
                }
                Section {
                    HStack {
                        Label("Synced media", systemImage: "internaldrive")
                        Spacer()
                        Text(storageText).foregroundStyle(.secondary).monospacedDigit()
                    }
                    NavigationLink { MediaCleanupView() } label: {
                        HStack {
                            Label("Manage media", systemImage: "square.grid.2x2")
                            Spacer()
                            if pinnedCount > 0 {
                                Text("\(pinnedCount) kept").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                    Picker("Delete local media older than", selection: $settings.localMediaMaxDays) {
                        Text("Never").tag(0)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("6 months").tag(180)
                        Text("1 year").tag(365)
                    }
                    .tint(HavenTheme.pink)
                    Picker("Keep local media under", selection: $settings.localMediaMaxGB) {
                        Text("No limit").tag(0)
                        Text("1 GB").tag(1)
                        Text("2 GB").tag(2)
                        Text("5 GB").tag(5)
                        Text("10 GB").tag(10)
                        Text("25 GB").tag(25)
                    }
                    .tint(HavenTheme.pink)
                    // These two are NOT alternatives, and briefly shipping only the second one was a
                    // mistake. Cleanup frees space on THIS device by deleting blobs no post, message
                    // or scheduled send still references. Re-optimize re-encodes media already out in
                    // the circles so it gets smaller for EVERY member holding it. Different scope,
                    // different blast radius, different reason to reach for them: "my phone is full
                    // now" is not the same problem as "I shared 300 MB of video last year".
                    Button {
                        // Posts missing on this device make their media look unused: say so first.
                        if MediaSweepGuard.isHeld() { confirmingCleanup = true } else { cleanUpMedia() }
                    } label: {
                        HStack {
                            Label(cleaningMedia ? "Cleaning up…" : "Clean up unused media", systemImage: "trash")
                            Spacer()
                            if cleaningMedia { ProgressView() }
                            else if let cleanupResult {
                                Text(cleanupResult).foregroundStyle(.secondary).font(.caption).monospacedDigit()
                            }
                        }
                    }
                    .disabled(cleaningMedia)
                    .alert("Some of your posts may be missing", isPresented: $confirmingCleanup) {
                        Button("Clean up anyway", role: .destructive) { cleanUpMedia() }
                        Button("Keep them", role: .cancel) {}
                    } message: {
                        Text("Haven lost its saved history on this device. Photos and videos it calls unused may belong to posts that can still come back.")
                    }
                    ReoptimizeMediaRow(onFinished: { await measureStorage() })
                    NavigationLink { RecoverDetailsView() } label: { Label("Recover details", systemImage: "wand.and.stars") }
                        .accessibilityIdentifier("settings.recoverDetails")
                } header: { Text("Storage") }
                footer: {
                    Text("**Clean up** frees space on this device only. **Re-optimize** re-shares smaller copies for everyone. Kept items are never removed; evicted posts re-download on demand.")
                }
                .task { await measureStorage(); historyCopyAt = await FeedStore.shared.historyCopyKeptAt() }
                if historyCopyAt != nil || historyCopyResult != nil {
                    EarlierHistorySection(keptAt: $historyCopyAt, result: $historyCopyResult)
                }
                Section {
                    NavigationLink { RelaysView() } label: {
                        Label("Relays", systemImage: "antenna.radiowaves.left.and.right")
                    }
                } footer: {
                    Text("Where your circles' sealed posts & media wait for people who were offline.")
                }
                Section {
                    NavigationLink { BlockedPeopleView() } label: {
                        Label("Blocked people", systemImage: "hand.raised.fill")
                    }
                } footer: {
                    Text("People you've blocked can't see your posts or reach you. Unblock anyone here.")
                }
                Section {
                    NavigationLink { IdentityBackupView(account: account, accountStore: accountStore) } label: {
                        Label("Identity & iCloud backup", systemImage: "icloud.fill")
                    }
                } footer: {
                    Text("Back up your identity to iCloud, move it with a QR code, or restore one here.")
                }
                Section {
                    NavigationLink { AuthorizedDevicesView(accountStore: accountStore) } label: {
                        Label("Devices", systemImage: "laptopcomputer.and.iphone")
                    }
                } footer: {
                    Text("Link your other devices — each gets its own revocable key, never your master key.")
                }
                Section {
                    NavigationLink {
                        AdvancedView(account: account, accountStore: accountStore, onReset: onReset)
                    } label: {
                        Label("Advanced", systemImage: "wrench.and.screwdriver")
                    }
                } footer: {
                    Text("Technical details, your identity, and starting over.")
                }

                SupportSection(app: .haven)
                LoveThisAppSection(app: .haven)
                // Settings carried no version or privacy row. AboutSection reads
                // the version from the app bundle (iOS and macOS alike) and links
                // the one policy URL.
                AboutSection(app: .haven)
                Section {
                    NavigationLink {
                        LicensesView()
                    } label: {
                        Label("Open source licenses", systemImage: "doc.text")
                    }
                    .accessibilityIdentifier("settings.licenses")
                }
            }
            .formStyle(.grouped)   // grouped sections (not macOS right-aligned columns)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle("Settings")
        .havenInlineNavTitle()
        // Settings covers the feed — the post song behind it must stop. Applied on the DESTINATION
        // rather than at each presentation site so it holds wherever this is opened from.
        .havenPausesPostAudio()
        .sheet(isPresented: $showInstagramImport) {
            let cid = FeedStore.shared.activeCircleId
            InstagramImportView(
                circleId: cid,
                circleName: CircleSettingsStore.shared.displayName(
                    cid, real: FeedStore.shared.circles.first(where: { $0.id == cid })?.name ?? "your circle")
            )
        }
    }
}

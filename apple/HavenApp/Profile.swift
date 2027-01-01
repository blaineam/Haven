import SwiftUI
import PhotosUI

/// The user's chosen display name, emoji, and optional profile photo. Not PII
/// collection — it lives on this device and is only ever shared, end-to-end, with
/// people you connect to.
@MainActor
final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()

    // Demo seeding overwrites these in memory (PII-free synthetic profile) but must NEVER persist —
    // otherwise the demo "Riley Avery" profile lands in the real (shared-container) defaults.
    @Published var displayName: String { didSet { if !DemoEnv.isDemo { fields.set(displayName, forKey: nameKey) }; stamp("name") } }
    @Published var emoji: String { didSet { if !DemoEnv.isDemo { fields.set(emoji, forKey: emojiKey) }; stamp("emoji"); FeedStore.shared.rebroadcastProfile() } }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: doneKey) } }
    /// A short bio + a link the user chooses to show — a little "business card" shared,
    /// signed and end-to-end, with the people they connect to.
    @Published var bio: String { didSet { if !DemoEnv.isDemo { fields.set(bio, forKey: bioKey) }; stamp("bio") } }
    @Published var link: String { didSet { if !DemoEnv.isDemo { fields.set(link, forKey: linkKey) }; stamp("link") } }
    @Published private(set) var avatar: PlatformImage?
    /// Whether this device holds enough of the picture behind the photo to move and zoom it again.
    @Published private(set) var canAdjustAvatar = false

    /// LAST-WRITER-WINS timestamps per profile field ("name"/"emoji"/"bio"/"link"/"avatar"), so two of
    /// your own devices don't overwrite each other's profile every sync (the endless ping-pong where
    /// "non-empty always wins" = "whoever synced last wins"). Stamped ONLY on a real LOCAL edit — a
    /// value applied FROM sync must not re-stamp (that's what kept the cycle going). Namespaced per identity.
    private(set) var fieldTs: [String: UInt64] = [:]
    private var applyingRemote = false
    private var fieldTsKey: String { key("haven.profileFieldTs.v1") }
    private func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
    private func stamp(_ field: String) {
        guard !applyingRemote, !DemoEnv.isDemo else { return }
        fieldTs[field] = nowMs()
        fields.set(fieldTs.mapValues { NSNumber(value: $0) }, forKey: fieldTsKey)
        // A real LOCAL edit (the guard above already excludes sync-applied values) should reach the
        // user's other devices in seconds, not on the 2-minute periodic pass. Debounced — typing a
        // bio restamps per keystroke commit but coalesces into one forced self-sync.
        FeedStore.shared.nudgeSelfSyncSoon()
    }
    func fieldTimestamp(_ field: String) -> UInt64 { fieldTs[field] ?? 0 }
    private func loadFieldTs() {
        fieldTs = (fields.dictionary(forKey: fieldTsKey) as? [String: NSNumber])?.mapValues { $0.uint64Value } ?? [:]
    }

    /// Apply a REMOTE profile field only if its timestamp is NEWER than our local edit (LWW). The write
    /// goes through the normal setter (so the UI + card refresh) but is flagged so it isn't re-stamped.
    /// Empty values are allowed to win when newer — a deliberate clear must propagate. Returns whether applied.
    @discardableResult func applyRemote(_ field: String, string: String, ts: UInt64) -> Bool {
        guard ts > fieldTimestamp(field) else { return false }
        applyingRemote = true
        switch field {
        case "name":  if string != displayName { displayName = string }
        case "emoji": if !string.isEmpty, string != emoji { emoji = string }   // never an empty emoji (has a default)
        case "bio":   if string != bio { bio = string }
        case "link":  if string != link { link = string }
        default: break
        }
        applyingRemote = false
        fieldTs[field] = ts
        fields.set(fieldTs.mapValues { NSNumber(value: $0) }, forKey: fieldTsKey)
        return true
    }
    @discardableResult func applyRemoteAvatar(base64: String, ts: UInt64) -> Bool {
        guard ts > fieldTimestamp("avatar") else { return false }
        applyingRemote = true
        if base64.isEmpty { setAvatar(nil) }
        else if let data = Data(base64Encoded: base64), let img = PlatformImage(data: data) { setAvatar(img) }
        applyingRemote = false
        fieldTs["avatar"] = ts
        fields.set(fieldTs.mapValues { NSNumber(value: $0) }, forKey: fieldTsKey)
        return true
    }

    private let defaults = UserDefaults.standard
    /// Who I am is sealed (`SealedPrefs`); the app's own flags stay in `defaults`.
    private let fields = SealedPrefs.personal
    /// Profile fields are namespaced per identity (by node-id hex) so each identity keeps its own
    /// name/photo/emoji/bio/link, and switching identities loads the right one. `onboarded` stays
    /// global — it's about the app, not an identity.
    private var ns: String = AccountStore.currentNodeHex()
    private func key(_ base: String) -> String { ns.isEmpty ? base : "\(base).\(ns)" }
    private var nameKey: String { key("haven.displayName") }
    private var emojiKey: String { key("haven.emoji") }
    private let doneKey = "haven.onboarded"
    private var bioKey: String { key("haven.bio") }
    private var linkKey: String { key("haven.link") }

    private init() {
        let d = UserDefaults.standard, f = SealedPrefs.personal
        let ns0 = AccountStore.currentNodeHex()
        Self.migrateLegacyIfNeeded(ns: ns0, d: d)
        func k(_ base: String) -> String { ns0.isEmpty ? base : "\(base).\(ns0)" }
        displayName = f.string(forKey: k("haven.displayName")) ?? ""
        emoji = f.string(forKey: k("haven.emoji")) ?? "🌿"
        onboarded = d.bool(forKey: "haven.onboarded")
        bio = f.string(forKey: k("haven.bio")) ?? ""
        link = f.string(forKey: k("haven.link")) ?? ""
        avatar = Self.loadAvatar(ns: ns0)
        loadFieldTs()
        canAdjustAvatar = hasAdjustableAvatar

        // DEBUG-only, matching TermsStore: a release build always runs real onboarding, whatever
        // it is launched with.
        #if DEBUG
        if ProcessInfo.processInfo.environment["HAVEN_SKIP_ONBOARDING"] == "1" || UITestMode.skipsOnboarding {
            if displayName.isEmpty { displayName = "You" }
            onboarded = true
        }
        #endif
    }

    /// Re-read all profile fields for the now-current identity (call right after an identity switch
    /// / reset). Republishes to the UI; the emoji didSet re-broadcasts this identity's card.
    func reloadForCurrentIdentity() {
        ns = AccountStore.currentNodeHex()
        Self.migrateLegacyIfNeeded(ns: ns, d: defaults)
        applyingRemote = true   // loading persisted values must NOT re-stamp them as fresh local edits
        displayName = fields.string(forKey: nameKey) ?? ""
        bio = fields.string(forKey: bioKey) ?? ""
        link = fields.string(forKey: linkKey) ?? ""
        emoji = fields.string(forKey: emojiKey) ?? "🌿"
        avatar = Self.loadAvatar(ns: ns)
        canAdjustAvatar = hasAdjustableAvatar
        applyingRemote = false
        avatarB64Cache = nil
        loadFieldTs()
    }

    /// One-time: copy the pre-namespacing (global) profile into the CURRENT identity's namespace so
    /// existing users keep their name/photo on the identity they're already using. Identities created
    /// afterward start blank (the flag stops legacy values leaking into every new identity).
    private static func migrateLegacyIfNeeded(ns: String, d: UserDefaults) {
        guard !ns.isEmpty, !d.bool(forKey: "haven.profile.migrated") else { return }
        d.set(true, forKey: "haven.profile.migrated")
        let f = SealedPrefs.personal
        for base in ["haven.displayName", "haven.emoji", "haven.bio", "haven.link"] {
            if let v = f.string(forKey: base) { f.set(v, forKey: "\(base).\(ns)") }
        }
        let legacy = avatarURL(ns: "")
        let target = avatarURL(ns: ns)
        if FileManager.default.fileExists(atPath: legacy.path),
           !FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.copyItem(at: legacy, to: target)
        }
    }

    /// A small (≤192px) JPEG of the avatar, base64-encoded — light enough to ride the signed
    /// profile card so circle members see your real photo. Empty when there's no photo.
    /// Cached: re-rendering the JPEG on every handshake reply was heavy enough to hitch the main
    /// thread under a burst of handshakes — invalidated whenever the photo changes (`setAvatar`).
    private var avatarB64Cache: String?
    var avatarBase64: String {
        if let c = avatarB64Cache { return c }
        guard let avatar else { avatarB64Cache = ""; return "" }
        // Cross-platform downscale (Platform.swift) — was UIGraphicsImageRenderer (iOS-only).
        let small = avatar.downscaled(maxDimension: 192)
        let b64 = small.jpegData(compressionQuality: 0.7)?.base64EncodedString() ?? ""
        avatarB64Cache = b64
        return b64
    }

    /// Use a photo just moved and zoomed, and keep what it was cut from (on this device only) so it can be adjusted again.
    func setAvatar(_ pick: AvatarPick) {
        setAvatar(pick.image)   // clears what the previous photo was cut from
        if let data = pick.source.jpegData(compressionQuality: 0.85) {
            try? data.write(to: Self.avatarSourceURL(ns: ns))
            try? JSONEncoder().encode(pick.crop).write(to: Self.avatarCropURL(ns: ns))
        }
        canAdjustAvatar = hasAdjustableAvatar
    }

    /// The current photo's picture and crop, for the crop screen. A photo set before Haven could crop was kept whole, so
    /// it can be adjusted too; one that came from another of your devices is too small to.
    func avatarCropRequest() -> AvatarCropRequest? {
        guard canAdjustAvatar, let avatar else { return nil }
        if let source = (try? Data(contentsOf: Self.avatarSourceURL(ns: ns))).flatMap({ PlatformImage(data: $0) }) {
            let crop = (try? Data(contentsOf: Self.avatarCropURL(ns: ns)))
                .flatMap { try? JSONDecoder().decode(AvatarCrop.self, from: $0) }
            return AvatarCropRequest(source: source, crop: crop ?? AvatarCrop())
        }
        return AvatarCropRequest(source: avatar.avatarSource())
    }

    private var hasAdjustableAvatar: Bool {
        guard let avatar else { return false }
        if FileManager.default.fileExists(atPath: Self.avatarSourceURL(ns: ns).path) { return true }
        return min(avatar.pixelSize.width, avatar.pixelSize.height) >= CGFloat(AvatarCrop.wireSide * 1.5)
    }

    /// Set or clear the custom profile photo (emoji remains the fallback).
    func setAvatar(_ image: PlatformImage?) {
        stamp("avatar")   // a user edit bumps the LWW timestamp (no-op when applying a remote value)
        avatar = image
        avatarB64Cache = nil   // re-encode lazily next time the card is built
        let url = Self.avatarURL(ns: ns)
        if let image, let data = image.jpegData(compressionQuality: 0.85) {
            try? data.write(to: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        // Whatever the last photo was cut from goes with it.
        try? FileManager.default.removeItem(at: Self.avatarSourceURL(ns: ns))
        try? FileManager.default.removeItem(at: Self.avatarCropURL(ns: ns))
        canAdjustAvatar = hasAdjustableAvatar
        FeedStore.shared.rebroadcastProfile()   // push my new photo to people I'm connected to
    }

    /// Per-identity avatar file (`ns` empty = the legacy global file, used for migration).
    private static func avatarURL(ns: String) -> URL {
        avatarFile(ns.isEmpty ? "haven-avatar.jpg" : "haven-avatar-\(ns).jpg")
    }
    /// The picture the photo was cut from, and the crop. A reset deletes every file whose name starts with "haven-avatar".
    private static func avatarSourceURL(ns: String) -> URL { avatarFile("haven-avatar-source-\(ns).jpg") }
    private static func avatarCropURL(ns: String) -> URL { avatarFile("haven-avatar-crop-\(ns).json") }
    private static func avatarFile(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }
    private static func loadAvatar(ns: String) -> PlatformImage? {
        (try? Data(contentsOf: avatarURL(ns: ns))).flatMap { PlatformImage(data: $0) }
    }

    static let avatarChoices = ["🌿", "🌸", "🔥", "⭐️", "🦊", "🐢", "🌊", "🍯", "🎈", "🪴", "🦋", "🌙"]
}

/// A profile avatar: the custom photo if set, otherwise the emoji on a brand circle.
struct HavenAvatar: View {
    var image: PlatformImage?
    var emoji: String
    var size: CGFloat
    var gradient: LinearGradient = HavenTheme.brand

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image).resizable().scaledToFill()
            } else {
                gradient.overlay(Text(emoji).font(.system(size: size * 0.5)))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// Another person's avatar — their synced photo, else their synced emoji, else an initialed
/// gradient. Resolved from the signed profile card we stored on the contact.
struct PeerAvatar: View {
    let nodeHex: String
    let name: String
    var size: CGFloat = 34
    @ObservedObject private var contacts = ContactsStore.shared

    var body: some View {
        if let img = contacts.avatarImage(forNodePrefix: nodeHex) {
            HavenAvatar(image: img, emoji: "", size: size)
        } else if let e = contacts.emoji(forNodePrefix: nodeHex), !e.isEmpty {
            HavenAvatar(image: nil, emoji: e, size: size)
        } else {
            Circle()
                .fill(LinearGradient(colors: [HavenTheme.amber, HavenTheme.pink], startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size)
                .overlay(Text(String(name.prefix(1))).font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(.white))
        }
    }
}

#if os(macOS)
/// Native macOS single-image picker via `NSOpenPanel` (no PHPicker presentation on Mac).
/// Renders nothing; opens the panel on appear and returns the chosen image.
struct SingleImagePicker: View {
    var onPicked: (PlatformImage) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear.onAppear {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            if panel.runModal() == .OK, let url = panel.url, let img = PlatformImage.avatarSource(at: url) {
                onPicked(img)
            }
            dismiss()
        }.havenPausesPostAudio()
    }
}
#else
/// Single-image picker (Photos library) returning a `PlatformImage`.
struct SingleImagePicker: UIViewControllerRepresentable {
    var onPicked: (PlatformImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: SingleImagePicker
        init(_ parent: SingleImagePicker) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            defer { parent.dismiss() }
            guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: PlatformImage.self) else { return }
            provider.loadObject(ofClass: PlatformImage.self) { object, _ in
                if let img = (object as? PlatformImage)?.avatarSource() {
                    Task { @MainActor in self.parent.onPicked(img) }
                }
            }
        }
    }
}
#endif

/// Edit your name, emoji, and profile photo.
struct EditProfileSheet: View {
    @ObservedObject private var profile = ProfileStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showPhotoPicker = false
    @State private var cropRequest: AvatarCropRequest?
    // Edit LOCAL copies of the text fields, not the live store. Self-sync writes incoming profile values
    // straight into ProfileStore; binding the text fields to it made them jump/swap mid-type whenever a
    // sync landed. We seed these once on appear and commit them back on Done/dismiss (last write wins).
    @State private var name = ""
    @State private var bio = ""
    @State private var link = ""
    @State private var loaded = false

    private func commit() {
        if profile.displayName != name { profile.displayName = name }
        if profile.bio != bio { profile.bio = bio }
        if profile.link != link { profile.link = link }
    }

    var body: some View {
        #if os(macOS)
        HavenMacSheet("Edit profile") {
            editColumn
        } footer: {
            Button("Done") { commit(); dismiss() }
                .accessibilityIdentifier("editProfileDone")
                .buttonStyle(BrandButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
        .havenPausesPostAudio()
        #else
        NavigationStack {
            ZStack {
                HavenBackground()
                ScrollView { editColumn }
            }
            .navigationTitle("Edit profile")
            .havenInlineNavTitle()
            .toolbar { ToolbarItem(placement: .havenConfirmTrailing) { Button("Done") { commit(); dismiss() }.havenToolbarPill(tint: HavenTheme.pink).accessibilityIdentifier("editProfileDone") } }
        }
        .havenPausesPostAudio()
        #endif
    }

    private var editColumn: some View {
        VStack(spacing: 22) {
            Color.clear.frame(height: 0)
                .onDisappear { commit(); FeedStore.shared.rebroadcastProfile() }   // save edits + sync to contacts
            HavenAvatar(image: profile.avatar, emoji: profile.emoji, size: 110)
                .shadow(color: HavenTheme.pink.opacity(0.3), radius: 14, y: 8)

            // Side by side where they fit; three long labels don't on a small phone or in larger text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { photoButtons }
                VStack(spacing: 10) { photoButtons }
            }

            // Fields carry exactly ONE surface (glass) — the default macOS field style
            // painted its own bezel + focus ring inside the custom shapes.
            TextField("Your name", text: $name)
                .accessibilityIdentifier("editName")
                .font(.title3).multilineTextAlignment(.center)
                .havenPillField()
                .padding(.horizontal, 30)

            VStack(spacing: 10) {
                TextField("Add a short bio", text: $bio, axis: .vertical)
                    .accessibilityIdentifier("editBio")
                    .lineLimit(1...3)
                    .havenAutocap(.sentences)
                    .textFieldStyle(.plain)
                    .padding(12)
                    .havenGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                TextField("Add a link (e.g. yoursite.com)", text: $link)
                    .havenAutocap(.never)
                    .autocorrectionDisabled()
                    .havenURLKeyboard()
                    .textFieldStyle(.plain)
                    .padding(12)
                    .havenGlass(in: Capsule())
            }
            .font(.subheadline).padding(.horizontal, 24)
            Text("Your bio and link show on your profile for the people in your circle.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.horizontal, 30)

            Text(profile.avatar == nil ? "Pick an emoji" : "Emoji (used if you remove your photo)")
                .font(.footnote).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                ForEach(ProfileStore.avatarChoices, id: \.self) { e in
                    Text(e).font(.system(size: 30)).frame(width: 44, height: 44)
                        .background(profile.emoji == e ? AnyShapeStyle(HavenTheme.brandHorizontal.opacity(0.25)) : AnyShapeStyle(Color(.secondarySystemFill)), in: Circle())
                        .overlay(Circle().strokeBorder(profile.emoji == e ? HavenTheme.pink : .clear, lineWidth: 2))
                        .onTapGesture { withAnimation(HavenTheme.snappy) { profile.emoji = e } }
                }
            }.padding(.horizontal, 20)
        }
        .padding(.vertical, 20)
        .frame(maxWidth: 520)                     // one readable column on wide macOS windows
        .frame(maxWidth: .infinity)
        .onAppear {
            guard !loaded else { return }   // seed once; later syncs won't clobber what you're typing
            name = profile.displayName; bio = profile.bio; link = profile.link
            loaded = true
        }
        .avatarPhotoFlow(showPicker: $showPhotoPicker, request: $cropRequest) { profile.setAvatar($0) }
    }

    @ViewBuilder private var photoButtons: some View {
        Button { showPhotoPicker = true } label: {
            Label(profile.avatar == nil ? "Add photo" : "Change photo", systemImage: "photo")
        }.buttonStyle(.bordered).tint(HavenTheme.pink)
        if profile.canAdjustAvatar {
            Button { cropRequest = profile.avatarCropRequest() } label: {
                Label("Adjust", systemImage: "crop")
            }.buttonStyle(.bordered).tint(HavenTheme.pink)
                .accessibilityIdentifier("editProfileAdjustPhoto")
        }
        if profile.avatar != nil {
            Button(role: .destructive) { profile.setAvatar(nil) } label: {
                Label("Remove", systemImage: "trash")
            }.buttonStyle(.bordered)
        }
    }
}

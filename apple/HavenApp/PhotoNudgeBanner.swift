import SwiftUI

/// This device's record of the photo suggestion being waved away.
@MainActor
final class PhotoNudgeStore: ObservableObject {
    static let shared = PhotoNudgeStore()

    @Published private(set) var state: PhotoNudge
    private let d = UserDefaults.standard
    private let key = "haven.photoNudge"

    private init() {
        state = d.data(forKey: key).flatMap { try? JSONDecoder().decode(PhotoNudge.self, from: $0) } ?? PhotoNudge()
    }

    func dismiss(now: Date = Date()) {
        state.dismiss(now: now)
        if let data = try? JSONEncoder().encode(state) { d.set(data, forKey: key) }
    }

    /// Factory reset (mirrors `RelayNudgeStore.wipe`).
    func wipe() { state = PhotoNudge(); d.removeObject(forKey: key) }
}

/// Suggests a profile photo at the top of the feed, in the relay nudge's look. Tapping it goes straight to the photo
/// picker and the crop. It waits its turn: with a request, a transfer or the relay nudge showing, it stays away.
struct PhotoNudgeBanner: View {
    let circleId: String
    @ObservedObject private var nudge = PhotoNudgeStore.shared
    @ObservedObject private var profile = ProfileStore.shared
    @ObservedObject private var contacts = ContactsStore.shared
    @ObservedObject private var connections = ConnectionsStore.shared
    @ObservedObject private var handoff = HistoryHandoff.shared
    // Feed the relay nudge's own gate.
    @ObservedObject private var relayNudge = RelayNudgeStore.shared
    @ObservedObject private var relays = RelayMailboxStore.shared
    @ObservedObject private var host = RelayHost.shared
    @ObservedObject private var store = FeedStore.shared
    @State private var showPicker = false
    @State private var cropRequest: AvatarCropRequest?
    /// Tapped: whatever else turns up, stay until the picking is over, because the picker and the crop hang off this view.
    @State private var started = false

    private var alone: Bool {
        connections.pending.isEmpty && handoff.status.phase == .idle && !relayNudge.shouldShow(for: circleId)
    }

    private var shown: Bool {
        if cropRequest != nil { return true }
        return nudge.state.isDue(hasPhoto: profile.avatar != nil, friends: contacts.contacts.count) && (started || alone)
    }

    var body: some View {
        if shown {
            HStack(spacing: 12) {
                Button { started = true; showPicker = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.title2).foregroundStyle(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Add your photo")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            Text("Friends see it next to your posts, stories and messages.")
                                .font(.caption).foregroundStyle(.white.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("photoNudgeAdd")

                Button {
                    withAnimation(HavenTheme.smooth) { nudge.dismiss() }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(GlassIconButtonStyle(size: 26, tint: .white))
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("photoNudgeDismiss")
            }
            .padding(14)
            .background(HavenTheme.brandHorizontal, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
            .avatarPhotoFlow(showPicker: $showPicker, request: $cropRequest) { profile.setAvatar($0) }
        }
    }
}

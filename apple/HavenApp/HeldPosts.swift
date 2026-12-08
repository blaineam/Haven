import Foundation
import SwiftUI

/// A video I shared that friends further away have not been told about yet, because they could not
/// watch it: it is still on its way to the relay they would fetch it from. People nearby and my own
/// devices have it already. Announcing at once sent a notification for a video that could take any
/// length of time to arrive, and friends gave up on it.
struct HeldPost: Codable, Equatable, Identifiable {
    var id: String { eventId }
    let eventId: String
    let circleId: String
    /// The sealed event, exactly as authored.
    let env: Data
    let members: [String]
    let body: String
    let media: [String]
    let story: Bool
}

@MainActor
final class HeldPostStore: ObservableObject {
    static let shared = HeldPostStore()
    @Published private(set) var items: [HeldPost] = []

    /// True while the file exists but could not be read (locked device): never write over it.
    private var diskUnread = false

    private init() {
        switch SealedSidecar.read(fileURL, vault: StateVault.shared) {
        case .absent: break
        case .blocked: diskUnread = true
        case .data(let d):
            if let arr = try? JSONDecoder().decode([HeldPost].self, from: d) { items = arr }
        }
    }

    func isHeld(_ eventId: String) -> Bool { items.contains { $0.eventId == eventId } }

    func add(_ post: HeldPost) {
        items.removeAll { $0.eventId == post.eventId }
        items.append(post)
        save()
    }

    /// Take it out of the wait: returns it once, so it is announced once.
    @discardableResult
    func take(_ eventId: String) -> HeldPost? {
        guard let i = items.firstIndex(where: { $0.eventId == eventId }) else { return nil }
        let post = items.remove(at: i)
        save()
        return post
    }

    func wipe() {
        items = []
        diskUnread = false
        SealedSidecar.remove(fileURL)
    }

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-held-posts.json")
    }

    private func save() {
        if diskUnread {
            if case .data(let d) = SealedSidecar.read(fileURL, vault: StateVault.shared),
               let arr = try? JSONDecoder().decode([HeldPost].self, from: d) {
                let have = Set(items.map(\.eventId))
                items += arr.filter { !have.contains($0.eventId) }
                diskUnread = false
            } else { return }
        }
        guard let d = try? JSONEncoder().encode(items) else { return }
        // Holds the post's text until it is announced: sealed at rest and kept out of backups.
        SealedSidecar.write(d, to: fileURL, vault: StateVault.shared)
    }
}

/// Under my own post while it waits: how far the upload has come, and why friends do not see it yet.
struct HeldPostNotice: View {
    let eventId: String
    @ObservedObject private var held = HeldPostStore.shared
    @ObservedObject private var uploads = MediaUploadProgress.shared

    var body: some View {
        if let post = held.items.first(where: { $0.eventId == eventId }) {
            VStack(alignment: .leading, spacing: 4) {
                let videos = MediaVariants.displayRefs(post.media).filter { MediaKind(ref: $0) == .video }
                if let done = uploads.fraction(for: videos) {
                    HStack(spacing: 8) {
                        ProgressView(value: done).progressViewStyle(.linear)
                        Text(done, format: .percent.precision(.fractionLength(0)))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Uploading. Friends see this once they can play it. Friends nearby get it directly.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
    }
}

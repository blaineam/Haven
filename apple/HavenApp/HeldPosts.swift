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
    var media: [String]
    let story: Bool
    /// An edit that swaps files for smaller ones: the new files, all of which friends must be able to fetch first.
    /// Until then their devices keep the post as it was, with files that are there. nil = a new post.
    var needs: [String]? = nil
    /// The post or comment such an edit is about.
    var target: String? = nil
    var isSwap: Bool { needs != nil }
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
        // A newer swap of the same post replaces the one before: nobody uploads what that one waited for any more.
        items.removeAll { $0.eventId == post.eventId || ($0.target != nil && $0.target == post.target) }
        items.append(post)
        save()
    }

    /// A post still waiting whose files were made smaller meanwhile waits for the smaller ones.
    func nowNeeds(_ eventId: String, media: [String]) {
        guard let i = items.firstIndex(where: { $0.eventId == eventId }) else { return }
        items[i].media = media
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

    /// The post was taken back: a swap of its files waits for nothing.
    func dropSwaps(of target: String) -> Bool {
        guard items.contains(where: { $0.target == target }) else { return false }
        items.removeAll { $0.target == target }
        save()
        return true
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
    /// Publishes each time one of the files is through, and when a relay stops or starts answering.
    @ObservedObject private var uploader = BackgroundUploader.shared

    /// How much of the post is on a relay: whole photos and videos, plus the part of the one under way.
    static func progress(_ media: [String], waiting: Set<String>, uploading: String?, part: Double)
        -> (done: Int, total: Int, fraction: Double) {
        let n = UploadTally.count(media, there: { !waiting.contains($0) })
        guard n.total > 0 else { return (0, 0, 0) }
        var whole = Double(n.done)
        if let uploading, waiting.contains(uploading), UploadTally.item(of: uploading, in: media) == uploading {
            whole += min(1, max(0, part))
        }
        return (n.done, n.total, min(1, whole / Double(n.total)))
    }

    var body: some View {
        if let post = held.items.first(where: { $0.eventId == eventId }) {
            VStack(alignment: .leading, spacing: 4) {
                let queue = MediaBackupQueue.shared
                let now = queue.freshUploading
                let p = Self.progress(post.media, waiting: queue.freshPending(post.media, circleId: post.circleId),
                                      uploading: now, part: now.flatMap { uploads.state($0)?.fraction } ?? 0)
                ProgressView(value: p.fraction).progressViewStyle(.linear)
                HStack(spacing: 8) {
                    Text("\(p.done) of \(p.total) photos and videos")
                    Spacer(minLength: 0)
                    if uploader.progress.retryingCircles.contains(post.circleId) {
                        Text("Retrying (\(p.total - p.done) waiting)").foregroundStyle(.orange)
                    } else {
                        Text(p.fraction, format: .percent.precision(.fractionLength(0)))
                    }
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                if let why = queue.trouble(post.media, circleId: post.circleId) { UploadTroubleText(trouble: why) }
                (uploader.progress.retryingCircles.contains(post.circleId)
                 ? Text("No relay answers right now. This goes out by itself as soon as one does, and friends nearby get it directly.")
                 : Text("Uploading. Friends see this once they can play it. Friends nearby get it directly."))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
    }
}

/// Why an upload does not get on, in words its author can act on.
struct UploadTroubleText: View {
    let trouble: UploadTrouble

    static func text(_ t: UploadTrouble, relay: String) -> LocalizedStringKey {
        switch t {
        case .deviceFull: "There isn't enough free space on this device to upload. Free some up and uploading goes on by itself."
        case .relayFull: "The relay is almost out of space and takes no more files. Free some up there and uploading goes on by itself."
        case .fileMissing: "A file is no longer on this device, and no relay has it, so it can't be uploaded."
        case .refused: "“\(relay)” doesn't know this circle, so it takes no files from this device. Haven keeps trying. If it stays like this, whoever runs the relay can start it with a new relay link."
        case .unverified: "“\(relay)” can't verify this device. Haven keeps trying. Make sure the date and time are set automatically here and on the relay."
        case .fileTrouble: "A file couldn't be uploaded. Haven keeps trying."
        }
    }

    private var relayName: String {
        guard let hex = MediaBackupBackoff.refusingRelay else { return "" }
        return RelayMailboxStore.shared.entries[hex]?.name ?? RelayMailboxStore.shortName(hex)
    }

    var body: some View {
        Label(Self.text(trouble, relay: relayName), systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("upload.trouble")
    }
}

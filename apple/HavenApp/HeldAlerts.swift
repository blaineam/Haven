import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The wake for something I just shared, waiting until friends can see it (`AlertHold`). On disk while
/// it waits, sealed: closing the app in those seconds must not lose the alert, only delay it to the next
/// launch, when the upload it waits for goes again too.
struct HeldAlert: Codable, Equatable {
    /// The event's mailbox key: what friends fetch, and this alert's identity.
    let key: String
    let circleId: String
    /// The sealed event, for the push to carry when it is small enough.
    let env: Data
    let members: [String]
    /// The banner, without its send time (stamped when it goes). Empty: a silent wake, nothing to show.
    let banner: Data
    /// See `AlertHold.firstLooks`.
    let looks: [[String]]
    /// The event itself, so that taking it back takes this alert back too.
    var eventId: String? = nil
}

@MainActor
final class HeldAlertStore {
    static let shared = HeldAlertStore()
    private(set) var items: [HeldAlert] = []
    /// True while the file exists but could not be read (locked device): never write over it.
    private var diskUnread = false

    private init() { load() }

    private func load() {
        switch SealedSidecar.read(fileURL, vault: StateVault.shared) {
        case .absent: diskUnread = false
        case .blocked: diskUnread = true
        case .data(let d):
            diskUnread = false
            if let arr = try? JSONDecoder().decode([HeldAlert].self, from: d) {
                let have = Set(items.map(\.key))
                items += arr.filter { !have.contains($0.key) }
            }
        }
    }

    func add(_ a: HeldAlert) {
        items.removeAll { $0.key == a.key }
        items.append(a)
        if items.count > 200 { items.removeFirst(items.count - 200) }   // a burst never grows without bound
        save()
    }

    /// Take it out of the wait: true once, so it is sent once.
    func take(_ key: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.key == key }) else { return false }
        items.remove(at: i)
        save()
        return true
    }

    /// I took this event back before anyone was told about it: say nothing.
    func drop(eventId: String) {
        guard items.contains(where: { $0.eventId == eventId }) else { return }
        items.removeAll { $0.eventId == eventId }
        save()
    }

    func wipe() {
        items = []
        diskUnread = false
        SealedSidecar.remove(fileURL)
    }

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-held-alerts.json")
    }

    private func save() {
        if diskUnread { load() }
        guard !diskUnread, let d = try? JSONEncoder().encode(items) else { return }
        // Holds a line of the message until it goes out: sealed at rest and kept out of backups.
        SealedSidecar.write(d, to: fileURL, vault: StateVault.shared)
    }
}

/// Keeps iOS from suspending the app while `body` runs, ending with it or when the time is taken back.
@MainActor
func withBackgroundTime(_ name: String, _ body: @MainActor () async -> Void) async {
    #if canImport(UIKit)
    var id: UIBackgroundTaskIdentifier = .invalid
    func end() {
        let was = id
        id = .invalid
        if was != .invalid { UIApplication.shared.endBackgroundTask(was) }
    }
    id = UIApplication.shared.beginBackgroundTask(withName: name) {
        MainActor.assumeIsolated { end() }
    }
    defer { end() }
    #endif
    await body()
}

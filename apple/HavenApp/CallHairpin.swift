import Foundation

/// WebSocket call-media hairpin through the Haven path proxy (`/webrtc/hairpin`).
///
/// Free Cloudflare tunnels front **HTTPS + WebSocket**, not UDP TURN. When the circle fabric
/// has a public HTTPS origin (path-proxied DERP URL = media host), peers open a WSS per remote
/// and the proxy bipipes binary frames after a small JSON join.
///
/// Stock WebRTC media still tries ICE first. This path is the TCP/TLS fallback for hard NAT
/// when TURN/UDP is unavailable. v1: connection lifecycle + status; PCM media bridge can ride
/// the same binary frames (desktop already does when ICE fails).
@MainActor
final class CallHairpin {
    static let shared = CallHairpin()

    private var tasks: [String: URLSessionWebSocketTask] = [:]
    private var paired: Set<String> = []
    /// Delivered every inbound binary frame from a paired remote (the relay bipipes them opaque).
    /// `CallMediaBridge` decodes them into audio/video. Set before opening.
    var onBinary: ((_ remote: String, _ data: Data) -> Void)?
    /// Fired the instant a remote pairs, so the media bridge can start pushing frames.
    var onPaired: ((_ remote: String) -> Void)?
    #if DEBUG
    /// Hosted unit tests only: let `open` dial even under HAVEN_NO_NET — at a closed loopback port, never out.
    nonisolated(unsafe) static var testAllowOffline = false
    /// Remotes with a socket currently open or opening.
    var qaOpenRemotes: Set<String> { Set(tasks.keys) }
    /// Tests only: sees every frame handed to `send`, paired or not.
    var outboundTap: ((_ remote: String, _ data: Data) -> Void)?
    #endif
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 90
        c.urlCache = nil   // WebSocket only — never let it open the on-disk Cache.db
        return URLSession(configuration: c)
    }()

    /// Best fabric public base (DERP URL when path-proxied equals media origin).
    static func fabricBase() -> String? {
        let derp = UserDefaults.standard.stringArray(forKey: "haven.fabric.derpUrls") ?? []
        if let u = derp.first(where: { $0.hasPrefix("https://") || $0.hasPrefix("http://") }) {
            return u
        }
        return nil
    }

    /// The account (or this device's own key) whose node id is `me`: the one that may sign the join.
    private static func signer(for me: String) -> Account? {
        var candidates: [Account] = []
        if let seed = AccountStore.storedSeed(), let a = try? Account.fromSeed(seed: seed) { candidates.append(a) }
        candidates.append(DeviceKeyStore.deviceAccount())
        return candidates.first { $0.nodeIdHex().lowercased() == me.lowercased() }
    }

    /// Open (or keep) a hairpin to `remote` for this call session.
    func open(sessionId: String, me: String, remote: String) {
        #if DEBUG
        let allowed = !HavenNet.offline || Self.testAllowOffline
        #else
        let allowed = !HavenNet.offline
        #endif
        guard allowed else { return }   // HAVEN_NO_NET: no WSS to the path proxy
        guard !sessionId.isEmpty, !me.isEmpty, !remote.isEmpty, me != remote else { return }
        if tasks[remote] != nil { return }
        guard let base = Self.fabricBase(),
              let url = HavenHairpin.hairpinURL(fromPublicBase: base) else { return }

        // The relay refuses joins that are not signed by this node's key (members only).
        let signer = Self.signer(for: me)
        guard let join = HavenHairpin.joinObject(session: sessionId, me: me, remote: remote,
                                                 ts: UInt64(Date().timeIntervalSince1970),
                                                 sign: { signer?.signHairpinJoin(session: $0, remote: $1, tsSecs: $2) }) else {
            HavenLog.relay("hairpin join not signed for \(remote.prefix(8)) — not opening")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 90
        let task = session.webSocketTask(with: req)
        tasks[remote] = task
        task.resume()

        guard let data = try? JSONSerialization.data(withJSONObject: join),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] err in
            if let err {
                HavenLog.relay("hairpin join send failed \(remote.prefix(8)): \(err.localizedDescription)")
                Task { @MainActor in
                    self?.close(remote: remote)
                    // A failed join usually means the FRONT DOOR moved, not that the hairpin is
                    // broken: free tunnels rotate their hostname on every relay restart, and we go
                    // on dialing the old one because it still looks like a valid URL. Force the
                    // interface re-read so the next attempt uses the hostname the relay is actually
                    // serving — otherwise the fallback path stays dead until something else happens
                    // to notice, which in practice was never.
                    for hex in RelayMailboxStore.shared.relays(forCircle: FeedStore.shared.activeCircleId)
                    where hex.count == 64 {
                        FeedStore.shared.refreshRelayInterfaceIfNeeded(hex, force: true)
                    }
                }
            }
        }
        receiveLoop(remote: remote, task: task)
        HavenLog.relay("hairpin opening \(url.host ?? "?") → \(remote.prefix(8))…")
    }

    func openForRoster(sessionId: String, me: String, others: [String]) {
        for r in others where r != me {
            open(sessionId: sessionId, me: me, remote: r)
        }
    }

    func isPaired(_ remote: String) -> Bool { paired.contains(remote) }

    /// Send one media frame to a paired remote (fire-and-forget; real-time media tolerates loss,
    /// so a failed send is dropped, not retried — retrying would only add latency to a live call).
    func send(remote: String, _ data: Data) {
        #if DEBUG
        outboundTap?(remote, data)
        #endif
        guard paired.contains(remote), let task = tasks[remote] else { return }
        task.send(.data(data)) { _ in }
    }

    func close(remote: String) {
        tasks[remote]?.cancel(with: .goingAway, reason: nil)
        tasks.removeValue(forKey: remote)
        paired.remove(remote)
    }

    func closeAll() {
        for (_, t) in tasks {
            t.cancel(with: .goingAway, reason: nil)
        }
        tasks.removeAll()
        paired.removeAll()
    }

    /// One inbound WebSocket message from `remote`: a JSON control line (pairing, errors) or an
    /// opaque binary media frame. Internal so tests can drive it without a socket.
    func handleMessage(_ message: URLSessionWebSocketTask.Message, remote: String) {
        switch message {
        case .string(let text):
            if let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if obj["paired"] as? Bool == true
                    || (obj["ok"] as? Bool == true && obj["waiting"] as? Bool != true) {
                    if paired.insert(remote).inserted {
                        HavenLog.relay("hairpin paired \(remote.prefix(8))…")
                        onPaired?(remote)
                    }
                }
                if let err = obj["err"] as? String {
                    HavenLog.relay("hairpin err \(remote.prefix(8)): \(err)")
                }
            }
        case .data(let d):
            // Inbound media frame — hand to the bridge to decode into audio/video.
            onBinary?(remote, d)
        @unknown default:
            break
        }
    }

    private func receiveLoop(remote: String, task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                Task { @MainActor in self.close(remote: remote) }
            case .success(let message):
                Task { @MainActor in
                    self.handleMessage(message, remote: remote)
                    // Keep reading while task still tracked.
                    if self.tasks[remote] === task {
                        self.receiveLoop(remote: remote, task: task)
                    }
                }
            }
        }
    }
}

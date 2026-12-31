import Foundation
@testable import HavenUITestHost

/// A link of a given speed that every transfer shares: each open transfer gets its turn, a piece at a time.
/// Hosts in `silent`, and media in `stuck`, take a request and never answer.
final class SlowLink: @unchecked Sendable {
    let latency: Double, bytesPerSecond: Double
    var silent = Set<String>(), stuck = Set<String>()
    private let queue = DispatchQueue(label: "slow-link")
    private var open: [(all: Int, left: Int, arrived: @Sendable (Int, Bool) -> Void)] = []
    private var busy = false
    private var waiting: [Int: @Sendable (Int, Bool) -> Void] = [:], asked = 0, closed = false
    /// The link in use, so that the end of a test ends what is still on it.
    nonisolated(unsafe) static weak var current: SlowLink?

    init(latency: Double, bytesPerSecond: Double) { self.latency = latency; self.bytesPerSecond = bytesPerSecond }

    func install() {
        Self.current = self
        HavenHTTP.testPace = { [self] req, bytes, arrived in
            let path = req.url?.path(percentEncoded: false) ?? ""
            if silent.contains(req.url?.host ?? "") || stuck.contains(where: { path.contains($0) }) {
                queue.async { [self] in
                    guard !closed else { return arrived(-1, true) }
                    asked += 1
                    let id = asked
                    waiting[id] = arrived
                    queue.asyncAfter(deadline: .now() + (req.timeoutInterval > 0 ? req.timeoutInterval : 60)) {
                        self.waiting.removeValue(forKey: id)?(-1, true)
                    }
                }
                return
            }
            queue.asyncAfter(deadline: .now() + latency) {
                guard !self.closed else { return arrived(-1, true) }
                self.open.append((bytes, bytes, arrived))
                self.pump()
            }
        }
    }
    /// Every transfer still on the link fails now. Left alone, a request that hangs times out up to a minute later, in the
    /// middle of another test, and marks that test's relay as away.
    func hangUp() {
        let left = queue.sync {
            defer { closed = true; waiting = [:]; open = [] }
            return Array(waiting.values) + open.map(\.arrived)
        }
        left.forEach { $0(-1, true) }
    }
    private func pump() {
        guard !busy, !open.isEmpty else { return }
        busy = true
        let next = open.removeFirst(), piece = min(32 * 1024, next.left)
        queue.asyncAfter(deadline: .now() + Double(piece) / bytesPerSecond) {
            self.busy = false
            guard !self.closed else { return next.arrived(-1, true) }
            let left = next.left - piece, soFar = next.all - left
            if left > 0 {
                if soFar / 262_144 > (soFar - piece) / 262_144 { next.arrived(soFar, false) }
                self.open.append((next.all, left, next.arrived))
            } else { next.arrived(next.all, true) }
            self.pump()
        }
    }
}

/// An in-process relay + S3 bucket behind `HavenHTTP`'s test transport. The app's real HTTP lanes
/// (signed relay PUT/GET/HEAD/LIST, SigV4 bucket PUT/GET/HEAD/LIST) run against it with no network:
/// `install()` points the session at this handler and opens ONLY the HTTP lane
/// (`HavenNet.testHTTPLane`) — iroh, Multipeer, push and tunnels stay refused.
final class FakeWire: @unchecked Sendable {
    static let shared = FakeWire()
    static let relayHost = "relay.fake.test"
    static let relayBase = "https://relay.fake.test"
    /// A second relay with its OWN store (a circle served by two relays: mirroring, fan-out, failover).
    static let relay2Host = "relay2.fake.test"
    static let relay2Base = "https://relay2.fake.test"
    static let s3Host = "s3.fake.test"
    static let bucket = "fakebucket"

    struct Request { let method: String; let host: String; let path: String; let authorized: Bool }

    private let lock = NSLock()
    private var relay: [String: Data] = [:]
    private var relay2: [String: Data] = [:]
    private var down2 = false
    private var refusing2 = false
    private var bucketKV: [String: Data] = [:]
    private var log: [Request] = []
    private var _refuse = false
    private var _unreachable = false
    private var _dropMedia = false
    private var _stumble = 0
    /// Answer this many uploads of a file's PARTS with an error, then work again: Wi-Fi with a hiccup.
    var stumble: Int { get { lock.withLock { _stumble } } set { lock.withLock { _stumble = newValue } } }
    /// A poor connection for what is sent: `rate` bytes a second, on a clock that runs `speedup` times as fast as ours. Every
    /// `breaks`th upload breaks off, and one that takes longer than a relay waits for it is dropped, as haven-relay does.
    struct Uplink { var rate: Double, speedup: Double, breaks: Int }
    private var _uplink: Uplink?, _sentUp = 0, _lost = 0
    var uplink: Uplink? {
        get { lock.withLock { _uplink } }
        set {
            lock.withLock { _uplink = newValue; _sentUp = 0; _lost = 0 }
            guard let u = newValue else { HavenHTTP.testPace = nil; return }
            HavenHTTP.testPace = { req, bytes, arrived in
                let up = req.httpMethod == "PUT" ? Double(bytes) : 0
                let took = min(up / u.rate, UploadParts.limit(bytes)) / u.speedup
                DispatchQueue.global().asyncAfter(deadline: .now() + took) { arrived(bytes, true) }
            }
        }
    }
    /// Uploads that didn't make it over the poor connection.
    var lost: Int { lock.withLock { _lost } }
    private var _full = false
    private var spent = Set<String>()
    private var _sentTwice = 0
    /// So many questions about files (GET, HEAD) reach the relay a second time with the signature it has already seen: what
    /// URLSession does by itself when the connection drops before the answer. (Seen on macOS 26. It does not repeat a PUT.)
    var sentTwice: Int { get { lock.withLock { _sentTwice } } set { lock.withLock { _sentTwice = newValue } } }
    private var _busy = 0
    /// Answer so many requests 503: this device has asked for too much lately.
    var busy: Int { get { lock.withLock { _busy } } set { lock.withLock { _busy = newValue } } }
    private var _forgotten = false
    /// The relay knows no device of this account any more, until the account's list of devices reaches it again.
    var forgotten: Bool { get { lock.withLock { _forgotten } } set { lock.withLock { _forgotten = newValue } } }
    /// Answer every upload of a video with 507, as a relay does that is nearly out of disk space. By name, not size:
    /// a sealed photo grows with the number of friends in its circle.
    var full: Bool { get { lock.withLock { _full } } set { lock.withLock { _full = newValue } } }
    /// Fail only media reads (the account lane still answers): a blob nobody could be asked for.
    var dropMedia: Bool { get { lock.withLock { _dropMedia } } set { lock.withLock { _dropMedia = newValue } } }
    private var _ranged: [(path: String, bytes: Int)] = []
    /// Every relay GET answered partially (`Range: bytes=-N`, which haven-relay honors), with its size.
    var rangedReads: [(path: String, bytes: Int)] { lock.withLock { _ranged } }

    /// Answer every relay request 403 (the relay is up but does not know this device).
    var refuse: Bool { get { lock.withLock { _refuse } } set { lock.withLock { _refuse = newValue } } }
    /// Fail every connection (the relay is down).
    var unreachable: Bool { get { lock.withLock { _unreachable } } set { lock.withLock { _unreachable = newValue } } }

    /// The second relay's switches (the primary's are `refuse` / `unreachable`).
    var refuse2: Bool { get { lock.withLock { refusing2 } } set { lock.withLock { refusing2 = newValue } } }
    var unreachable2: Bool { get { lock.withLock { down2 } } set { lock.withLock { down2 = newValue } } }

    func install() {
        reset()
        HavenHTTP.testHandler = { req, body in FakeWire.shared.handle(req, body) }
        HavenNet.testHTTPLane = true
    }
    func uninstall() {
        SlowLink.current?.hangUp()
        HavenHTTP.testPace = nil
        HavenNet.testHTTPLane = false
        HavenHTTP.testHandler = nil
        reset()
    }
    func reset() {
        lock.withLock { relay = [:]; relay2 = [:]; bucketKV = [:]; log = []; _refuse = false; _unreachable = false; down2 = false; refusing2 = false; _ranged = []; _dropMedia = false; _stumble = 0; _full = false; spent = []; _sentTwice = 0; _busy = 0; _forgotten = false; _uplink = nil; _sentUp = 0; _lost = 0 }
    }

    // MARK: Inspecting and seeding the stores

    func relayKeys(prefix: String = "", host: String = FakeWire.relayHost) -> [String] {
        lock.withLock { (host == Self.relay2Host ? relay2 : relay).keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }
    func relayData(_ key: String, host: String = FakeWire.relayHost) -> Data? {
        lock.withLock { (host == Self.relay2Host ? relay2 : relay)[key] }
    }
    func putRelay(_ key: String, _ data: Data, host: String = FakeWire.relayHost) {
        lock.withLock { if host == Self.relay2Host { relay2[key] = data } else { relay[key] = data } }
    }
    /// Drop every key under `prefix` on one relay (a relay that lost its disk, or never held it).
    func removeRelay(prefix: String, host: String = FakeWire.relayHost) {
        lock.withLock {
            if host == Self.relay2Host { relay2 = relay2.filter { !$0.key.hasPrefix(prefix) } }
            else { relay = relay.filter { !$0.key.hasPrefix(prefix) } }
        }
    }
    func bucketKeys(prefix: String = "") -> [String] { lock.withLock { bucketKV.keys.filter { $0.hasPrefix(prefix) }.sorted() } }
    func bucketData(_ key: String) -> Data? { lock.withLock { bucketKV[key] } }
    func putBucket(_ key: String, _ data: Data) { lock.withLock { bucketKV[key] = data } }
    func requests(method: String? = nil, host: String? = nil) -> [Request] {
        lock.withLock { log.filter { (method == nil || $0.method == method) && (host == nil || $0.host == host) } }
    }

    // MARK: The wire

    typealias Answer = (status: Int, headers: [String: String], body: Data)
    private func ans(_ status: Int, _ body: Data = Data()) -> Answer { (status: status, headers: [:], body: body) }

    private func handle(_ req: URLRequest, _ body: Data?) -> Answer? {
        guard let url = req.url, let host = url.host else { return nil }
        let method = req.httpMethod ?? "GET"
        let path = url.path(percentEncoded: false)
        return lock.withLock {
            log.append(Request(method: method, host: host, path: path,
                               authorized: req.value(forHTTPHeaderField: "Authorization")?.isEmpty == false))
            switch host {
            case Self.relayHost, Self.relay2Host:
                let second = host == Self.relay2Host
                if second ? down2 : _unreachable { return nil }
                if second ? refusing2 : _refuse { return ans(403) }
                let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
                if method != "PUT", _sentTwice > 0, path.hasPrefix("/k/haven/media/") { _sentTwice -= 1; spent.insert(auth) }
                if !auth.isEmpty, !spent.insert(auth).inserted { return ans(401) }   // a signature is good for one use
                if _busy > 0, !second { _busy -= 1; return ans(503) }
                if _forgotten, !second {
                    guard method == "PUT", path.hasPrefix("/k/haven/devroster/") else { return ans(403) }
                    _forgotten = false
                }
                if path.hasPrefix("/k/") {
                    let key = String(path.dropFirst(3))
                    if method == "PUT", _stumble > 0, key.hasPrefix("haven/media/"), key.contains(".p/") {
                        _stumble -= 1
                        return ans(500)
                    }
                    if method == "PUT", let u = _uplink, let n = body?.count, n > 65_536 {
                        _sentUp += 1
                        if _sentUp % u.breaks == 0 || Double(n) / u.rate > UploadParts.limit(n) { _lost += 1; return ans(502) }
                    }
                    if method == "PUT", _full, key.hasPrefix("haven/media/vid_"), !key.contains(".c/") { return ans(507) }
                    switch method {
                    case "PUT": if second { relay2[key] = body ?? Data() } else { relay[key] = body ?? Data() }; return ans(200)
                    case "GET":
                        if _dropMedia, key.hasPrefix("haven/media/") { return nil }
                        guard let d = (second ? relay2 : relay)[key] else { return ans(404) }
                        if let range = req.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=-"),
                           let n = Int(range.dropFirst(7)), n > 0, n < d.count {
                            _ranged.append((key, n))
                            return ans(206, Data(d.suffix(n)))
                        }
                        return ans(200, d)
                    case "HEAD": return ans((second ? relay2 : relay)[key] != nil ? 200 : 404)
                    default: return ans(405)
                    }
                }
                if path.hasPrefix("/l/") {
                    let prefix = String(path.dropFirst(3))
                    let keys = (second ? relay2 : relay).keys.filter { $0.hasPrefix(prefix) }.sorted()
                    return ans(200, Data(keys.joined(separator: "\n").utf8))
                }
                return ans(404)
            case Self.s3Host:
                let root = "/\(Self.bucket)"
                if path == root || path == root + "/" {
                    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let prefix = items.first { $0.name == "prefix" }?.value ?? ""
                    let keys = bucketKV.keys.filter { $0.hasPrefix(prefix) }.sorted()
                    let xml = "<ListBucketResult>" + keys.map { "<Contents><Key>\($0.replacingOccurrences(of: "&", with: "&amp;"))</Key></Contents>" }.joined() + "</ListBucketResult>"
                    return ans(200, Data(xml.utf8))
                }
                if path.hasPrefix(root + "/") {
                    let key = String(path.dropFirst(root.count + 1))
                    switch method {
                    case "PUT": bucketKV[key] = body ?? Data(); return ans(200)
                    case "GET": if let d = bucketKV[key] { return ans(200, d) }; return ans(404)
                    case "HEAD": return ans(bucketKV[key] != nil ? 200 : 404)
                    default: return ans(405)
                    }
                }
                return ans(404)
            default:
                return ans(503)   // nothing else is reachable
            }
        }
    }
}

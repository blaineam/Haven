import Foundation

/// The one URLSession for relay, S3, push and DoH traffic — with NO URL cache.
///
/// `URLSession.shared` stores every eligible response in CFNetwork's on-disk SQLite cache
/// (`Library/Caches/<bundle>/Cache.db`). Nothing we fetch is ever served from it: relay requests
/// carry a one-shot nonce in their auth header, bodies are sealed blobs fetched once and held by
/// the app itself, and LIST polls are already deltas. So each poll was a pure cache insert + WAL
/// commit + LRU eviction — the 280 MB `NSURLStorageURLCacheDB` disk-write diagnostic on 2.0.0
/// (633). Foundation only; shared by the app, the Mac app and the notification extension.
enum HavenHTTP {
    static var session: URLSession { lock.withLock { current } }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = URLSession(configuration: makeConfiguration())
    nonisolated(unsafe) private static var renewed = Date.distantPast

    /// From here on everything goes over new connections; what is under way finishes on the old ones. A connection that died
    /// while the app was away, or with a change of network, is not noticed: requests go into it and wait until their time is up.
    /// (The old session is let go of, not invalidated: whoever still holds it may begin one more request on it, and on an
    /// invalidated one that ends the app. It has no delegate, so it goes away by itself.)
    static func renew(ifOlderThan seconds: TimeInterval = 5) {
        lock.withLock {
            guard abs(Date().timeIntervalSince(renewed)) > seconds else { return }
            renewed = Date()
            current = URLSession(configuration: makeConfiguration())
        }
    }

    /// A fresh copy of `session`'s configuration (tests attach a stub protocol to it).
    static func makeConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        // The default is 4 on a phone: two videos and an upload left one for all the posts, faces and stills from the
        // same relay. (HTTP/2 shares one connection and is not limited by this.)
        c.httpMaximumConnectionsPerHost = 12
        #if DEBUG
        c.protocolClasses = [TestTransport.self] + (c.protocolClasses ?? [])
        #endif
        return c
    }

    #if DEBUG
    /// Hosted unit tests (`HavenMacUnitTests`): answers every request this session makes from an
    /// in-process handler, so the relay and S3 HTTP lanes run for real with no network. Inert (the
    /// protocol declines every request) unless a test installs `testHandler`.
    nonisolated(unsafe) static var testHandler: (@Sendable (URLRequest, Data?) -> (status: Int, headers: [String: String], body: Data)?)?

    /// How long an answer of so many bytes takes to arrive (a slow link, a host that never answers). nil = at once.
    /// `arrived` may be told of parts on the way; `over` ends it, and with fewer than all bytes it timed out.
    nonisolated(unsafe) static var testPace: (@Sendable (_ request: URLRequest, _ bytes: Int, _ arrived: @escaping @Sendable (_ soFar: Int, _ over: Bool) -> Void) -> Void)?

    final class TestTransport: URLProtocol, @unchecked Sendable {
        /// The tests' own hosts stay here with no handler too: a request a finished test left behind would otherwise go
        /// out to the real network, fail there seconds later and mark the next test's relay as away.
        override class func canInit(with request: URLRequest) -> Bool {
            HavenHTTP.testHandler != nil || request.url?.host?.hasSuffix(".fake.test") == true
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var body = request.httpBody
            if body == nil, let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    data.append(buf, count: n)
                }
                stream.close()
                body = data
            }
            let answer = HavenHTTP.testHandler?(request, body)
            if let pace = HavenHTTP.testPace {
                let up = body?.count ?? 0, all = (answer?.body.count ?? 0) + up
                pace(request, all) { [self] soFar, over in
                    if over { finish(soFar >= all ? answer : nil, ranOut: soFar < all) } else { hand(answer, upTo: soFar - up) }
                }
            } else {
                finish(answer)
            }
        }
        private var handed = -1
        /// The first `end` bytes of the answer are here. The way a real one comes: its head, then the body bit by bit.
        private func hand(_ answer: (status: Int, headers: [String: String], body: Data)?, upTo end: Int) {
            guard let answer, let url = request.url, end >= 0 else { return }
            if handed < 0 {
                handed = 0
                let resp = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
            guard request.httpMethod != "HEAD", end > handed else { return }
            client?.urlProtocol(self, didLoad: Data(answer.body.dropFirst(handed).prefix(end - handed)))
            handed = end
        }
        private func finish(_ answer: (status: Int, headers: [String: String], body: Data)?, ranOut: Bool = false) {
            guard let answer, request.url != nil else {
                client?.urlProtocol(self, didFailWithError: URLError(ranOut ? .timedOut : .cannotConnectToHost))
                return
            }
            hand(answer, upTo: answer.body.count)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    #endif

    /// Keeps `URLCache.shared` (what AsyncImage and any other framework default-session caller
    /// use) in memory only, so nothing can rebuild the on-disk Cache.db behind our back. Call
    /// once, early at launch, before the first request.
    static func disableSharedDiskCache() {
        URLCache.shared = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0, directory: nil)
    }
}

/// The declared-length half of the prefetch byte ceiling (pure, unit tested).
enum BodyLimit {
    /// `expectedContentLength` is -1 when the server declared none (then the streaming cap decides).
    static func acceptsDeclared(_ expected: Int64, limit: Int) -> Bool {
        expected < 0 || expected <= Int64(limit)
    }
}

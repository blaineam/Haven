import Foundation
import Security
import SwiftUI
#if os(macOS)
import Darwin
import AppKit
#endif

/// macOS helper: spawn the bundled (or PATH) `cloudflared` binary as either
/// - a free **Quick Tunnel** (`*.trycloudflare.com`), or
/// - a **named** Cloudflare Tunnel using a Zero Trust install token + custom domain.
///
/// Reliability notes (free trycloudflare):
/// - Hostname is **ephemeral** — every restart gets a new `*.trycloudflare.com` URL; the old
///   one dies. Peers only learn the new URL via frame-19 reannounce.
/// - `stop()` must hard-kill *every* Haven-spawned cloudflared (tracked + orphan PIDs), not only
///   the last `Process` ref — otherwise toggle off/on leaves dual tunnels to :8674/:3340 and the
///   public URL never points at the path proxy again.
///
/// App Store note: ship `cloudflared` under `Contents/Helpers/` and code-sign it with the same
/// team identity as HavenMac. The binary is Apache-2.0 (Cloudflare). iOS has no helper-exec path —
/// this type is a no-op there.
@MainActor
final class CloudflaredTunnel: ObservableObject {
    static let shared = CloudflaredTunnel()

    #if DEBUG
    /// Hosted unit tests only: let `apply` / `startQuickDerp` run offline, with `testBinary` (a stand-in
    /// script) as the only thing they may spawn — never a real connector, never the network.
    nonisolated(unsafe) static var testAllowOffline = false
    nonisolated(unsafe) static var testBinary: URL?
    /// The sandboxed test host may read a script it wrote but not exec it, so the stand-in runs as
    /// `/bin/sh <testBinary> <connector args>` instead of being executed directly.
    nonisolated(unsafe) static var testRunViaShell = false
    #endif

    // Foundation.Process (subprocess spawn) exists on macOS only — never declare it on iOS
    // or Xcode Cloud's Haven iOS archive fails with "Cannot find type 'Process' in scope".
    #if os(macOS)
    // Both connectors mirror their PID into `CloudflaredChildGuard`, which the quit hook and the
    // crash signal handlers read — a signal handler cannot touch the main actor.
    private var process: Process? {
        didSet { CloudflaredChildGuard.set(slot: 0, pid: process?.processIdentifier ?? 0) }
    }
    /// Second free trycloudflare for the embedded DERP fabric bind (one origin per process).
    /// Prefer path-router single-tunnel mode; dual free tunnels are fallback only.
    private var derpProcess: Process? {
        didSet { CloudflaredChildGuard.set(slot: 1, pid: derpProcess?.processIdentifier ?? 0) }
    }
    /// Local origin we last pointed the *main* tunnel at (e.g. `http://127.0.0.1:8675`).
    private(set) var lastLocalHTTP: String?
    /// Persisted so a crash / lost Process ref still gets cleaned on next start/stop.
    private let pidDefaultsKey = "haven.relay.cloudflaredPids"
    #endif
    /// Live public URL from a spawned tunnel (trycloudflare or named). Settings UI shows this.
    @Published private(set) var publicURL: String?
    /// Live public URL for the DERP fabric quick tunnel (if any).
    /// Only set in dual free-tunnel fallback — when path proxy works this stays nil and
    /// fabric shares `publicURL`.
    @Published private(set) var derpPublicURL: String?
    /// True when the main tunnel targets the unified path proxy (`:8675`) so media + DERP +
    /// hairpin share one public origin. False when dual free tunnels (or media-only) are used.
    @Published private(set) var usesPathProxy = false
    /// Local origin the main connector targets, e.g. `http://127.0.0.1:8675`.
    @Published private(set) var localFrontDoor: String?
    /// Non-nil when a second free trycloudflare was started (path proxy unavailable). Shown in UI
    /// so dual tunnels are never invisible.
    @Published private(set) var dualTunnelNote: String?
    /// True when system DNS (getaddrinfo) cannot resolve the live free hostname (NXDOMAIN /
    /// "nodename nor servname") even though cloudflared is up. Common with router DNS filters —
    /// Safari and peers on the same network will also fail. DoH may still resolve the name.
    @Published private(set) var freeTunnelDNSBroken = false
    /// The background re-probe that can take the DNS notice back down (see
    /// `scheduleFreeTunnelDNSRecheck`). Cancelled on a new assessment or a tunnel restart.
    private var dnsRecheck: Task<Void, Never>?
    /// Human-readable DNS diagnosis for Settings (nil when healthy / not applicable).
    @Published private(set) var freeTunnelDNSNote: String?
    /// Absolute path of the main cloudflared log file (media / path-proxy tunnel).
    @Published private(set) var mainLogPath: String?
    /// Absolute path of the DERP dual-tunnel log (nil when single path-proxy).
    @Published private(set) var derpLogPath: String?
    /// Absolute path of our DNS diagnosis log (system vs DoH for free hostnames).
    @Published private(set) var dnsLogPath: String?

    /// Front-door policy: `auto` | `manual` | `bundled` (see docs/CLOUDFLARE-TUNNEL.md).
    /// Manual is first-class: operator runs any tunnel/proxy; Haven only announces the URL.
    var frontDoorMode: String {
        get {
            let s = (UserDefaults.standard.string(forKey: "haven.relay.frontDoor") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s == "manual" || s == "bundled" || s == "auto" { return s }
            // Legacy inference when mode key missing.
            if !configuredPublicURL.isEmpty {
                return tunnelToken.isEmpty ? "manual" : "bundled"
            }
            return "auto"
        }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            UserDefaults.standard.set(
                (v == "manual" || v == "bundled") ? v : "auto",
                forKey: "haven.relay.frontDoor"
            )
            // Keep autoTunnel in sync for older readers.
            autoEnabled = (frontDoorMode == "auto")
            objectWillChange.send()
        }
    }

    /// When true (default) and mode is auto with no custom domain, start free trycloudflare.
    var autoEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "haven.relay.autoTunnel") == nil { return true }
            return UserDefaults.standard.bool(forKey: "haven.relay.autoTunnel")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "haven.relay.autoTunnel")
            objectWillChange.send()
        }
    }

    /// Custom domain the circle should use (e.g. `https://relay.example.com`).
    var configuredPublicURL: String {
        get {
            (UserDefaults.standard.string(forKey: "haven.relay.publicURL") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            let t = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { UserDefaults.standard.removeObject(forKey: "haven.relay.publicURL") }
            else { UserDefaults.standard.set(t, forKey: "haven.relay.publicURL") }
            objectWillChange.send()
        }
    }

    /// Cloudflare Zero Trust tunnel install token (dashboard → Tunnels → Install connector).
    /// Used only in **bundled** mode.
    ///
    /// It is a credential for the operator's Cloudflare tunnel, so it lives in the Keychain (this
    /// device only, never synced), not in the preferences plist where older builds kept it; the
    /// first read migrates a plist value over and deletes it once the Keychain copy reads back.
    var tunnelToken: String {
        get {
            if let cachedTunnelToken { return cachedTunnelToken }
            let t = TunnelTokenStore.load()
            cachedTunnelToken = t
            return t
        }
        set {
            let t = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            TunnelTokenStore.save(t)
            cachedTunnelToken = t
            objectWillChange.send()
        }
    }
    private var cachedTunnelToken: String?

    /// Result of applying front-door prefs for this host start.
    struct FrontDoorResult {
        /// URL to put first in the announce list (if any).
        var announceURL: String?
        /// True when we spawned cloudflared (quick or named).
        var spawnedConnector: Bool
    }

    /// Record whether this front-door cycle uses the path proxy (single public origin).
    /// Call before/around `apply` so the UI can explain one vs two cloudflared processes.
    func setFrontDoorLayout(pathProxy: Bool, localPort: UInt16, dualNote: String? = nil) {
        usesPathProxy = pathProxy
        localFrontDoor = "http://127.0.0.1:\(localPort)"
        dualTunnelNote = dualNote
        if pathProxy {
            // Single-origin: clear any stale dual-DERP URL from a previous start.
            derpPublicURL = nil
        }
        objectWillChange.send()
    }

    /// Apply front-door mode. Manual never spawns cloudflared — only returns the announce URL.
    /// Always cleans orphans first so a previous toggle cannot leave dual free tunnels alive.
    ///
    /// Prefer calling with the **path-proxy port (8675)** when the router is up — one free tunnel
    /// then covers media + DERP. Dual free tunnels are only started via `startQuickDerp` when the
    /// path proxy is unavailable.
    func apply(port: UInt16) async -> FrontDoorResult {
        // HAVEN_NO_NET: a front door is a `cloudflared` connector process holding a live tunnel to
        // Cloudflare's edge — the most outward-facing thing the app can do. `RelayHost` is the only
        // caller and is already gated; this is the door itself.
        #if DEBUG
        let allowed = !HavenNet.offline || Self.testAllowOffline
        #else
        let allowed = !HavenNet.offline
        #endif
        guard allowed else { return FrontDoorResult(announceURL: nil, spawnedConnector: false) }
        await stopFully()
        // Brief settle so the previous free hostname/edge releases before we mint a new one.
        try? await Task.sleep(nanoseconds: 500_000_000)
        #if os(macOS)
        let mode = frontDoorMode
        let domain = Self.normalizePublicURL(configuredPublicURL)
        switch mode {
        case "manual":
            // Operator's tunnel/proxy — durable path if free/token Cloudflare goes away.
            return FrontDoorResult(announceURL: domain, spawnedConnector: false)
        case "bundled":
            guard let domain, !tunnelToken.isEmpty else {
                HavenLog.relay("cloudflared: bundled mode needs domain + tunnel token")
                return FrontDoorResult(announceURL: domain, spawnedConnector: false)
            }
            if let u = await startNamed(token: tunnelToken, publicURL: domain) {
                return FrontDoorResult(announceURL: u, spawnedConnector: true)
            }
            return FrontDoorResult(announceURL: domain, spawnedConnector: false)
        default: // auto
            if let domain, !tunnelToken.isEmpty {
                if let u = await startNamed(token: tunnelToken, publicURL: domain) {
                    return FrontDoorResult(announceURL: u, spawnedConnector: true)
                }
            }
            if let domain {
                return FrontDoorResult(announceURL: domain, spawnedConnector: false)
            }
            guard autoEnabled else {
                return FrontDoorResult(announceURL: nil, spawnedConnector: false)
            }
            if let u = await startQuick(port: port) {
                return FrontDoorResult(announceURL: u, spawnedConnector: true)
            }
            return FrontDoorResult(announceURL: nil, spawnedConnector: false)
        }
        #else
        // iOS: announce-only public URL if set.
        let domain = Self.normalizePublicURL(configuredPublicURL)
        return FrontDoorResult(announceURL: domain, spawnedConnector: false)
        #endif
    }

    /// Start the right tunnel for current prefs. Returns the public HTTPS URL to announce, or nil.
    @available(*, deprecated, message: "Use apply(port:) for manual vs bundled vs auto")
    func start(port: UInt16) async -> String? {
        await apply(port: port).announceURL
    }

    /// True when the main connector Process is still running (named or quick).
    var isMainConnectorAlive: Bool {
        #if os(macOS)
        process?.isRunning == true
        #else
        false
        #endif
    }

    /// True when we currently claim a public URL that requires a live connector.
    var expectsLiveConnector: Bool {
        #if os(macOS)
        if frontDoorMode == "manual" { return false }
        if process != nil { return true }
        let url = publicURL ?? ""
        if url.contains("trycloudflare.com") { return true }
        if !tunnelToken.isEmpty, !(configuredPublicURL.isEmpty) { return true }
        return false
        #else
        false
        #endif
    }

    /// Fire-and-forget stop for UI toggle — kills on a background queue.
    func stop() {
        #if os(macOS)
        let main = process
        let derp = derpProcess
        process = nil
        publicURL = nil
        lastLocalHTTP = nil
        derpProcess = nil
        derpPublicURL = nil
        usesPathProxy = false
        localFrontDoor = nil
        dualTunnelNote = nil
        dnsRecheck?.cancel(); dnsRecheck = nil
        freeTunnelDNSBroken = false
        freeTunnelDNSNote = nil
        // Keep log paths published so Settings can still open them after stop.
        persistTrackedPids([])
        DispatchQueue.global(qos: .userInitiated).async {
            Self.hardStopProcess(main)
            Self.hardStopProcess(derp)
            Self.killOrphanCloudflareds(except: [])
        }
        #endif
    }

    /// Directory for cloudflared + DNS diagnosis logs (`Application Support/Haven/logs`).
    nonisolated static func logsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Haven", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Open the logs folder in Finder (macOS).
    func revealLogsInFinder() {
        #if os(macOS)
        let dir = Self.logsDirectory()
        NSWorkspace.shared.open(dir)
        #endif
    }

    /// Awaitable full teardown — used before re-applying a front door so a new tunnel never
    /// races dual free tunnels still dying from the previous start.
    /// Does **not** clear layout flags (`usesPathProxy` / dual note) — those are set by the host
    /// before the next `apply` so the UI keeps explaining the planned layout during reconnect.
    func stopFully() async {
        #if os(macOS)
        let main = process
        let derp = derpProcess
        process = nil
        publicURL = nil
        lastLocalHTTP = nil
        derpProcess = nil
        // Keep derpPublicURL until host replaces layout — UI should not flash empty mid-recover.
        // Layout fields cleared only on full `stop()` (hosting off).
        persistTrackedPids([])
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                Self.hardStopProcess(main)
                Self.hardStopProcess(derp)
                Self.killOrphanCloudflareds(except: [])
                cont.resume()
            }
        }
        #endif
    }

    /// Free trycloudflare for a second local port (DERP fabric). Does **not** stop the media tunnel.
    /// Only use when the path router is unavailable (true dual-origin fallback).
    ///
    /// Sets `derpPublicURL` + `dualTunnelNote` so Settings shows **both** live hostnames —
    /// dual free tunnels must never be invisible.
    func startQuickDerp(port: UInt16) async -> String? {
        #if DEBUG
        let allowed = !HavenNet.offline || Self.testAllowOffline
        #else
        let allowed = !HavenNet.offline
        #endif
        guard allowed else { return nil }   // HAVEN_NO_NET: no second free tunnel either
        #if os(macOS)
        stopDerpOnly()
        usesPathProxy = false
        guard let bin = Self.findBinary() else {
            HavenLog.relay("cloudflared: binary not found for DERP tunnel")
            return nil
        }
        let local = "http://127.0.0.1:\(port)"
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["tunnel", "--url", local, "--no-autoupdate", "--protocol", "http2"]
        let ready = ReadyBox()
        guard attachDerp(proc: proc, ready: ready) else { return nil }

        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            if let url = ready.url {
                derpPublicURL = url
                rememberPid(proc.processIdentifier)
                let media = publicURL ?? "(media tunnel)"
                dualTunnelNote =
                    "Path proxy unavailable — two free tunnels: media \(media) → "
                    + (localFrontDoor ?? "http://127.0.0.1:8674")
                    + "; DERP fabric \(url) → \(local)"
                HavenLog.relay(
                    "cloudflared: dual free tunnel (DERP) \(url) → \(local) "
                        + "(media \(media)); UI shows both URLs"
                )
                objectWillChange.send()
                return url
            }
            if !proc.isRunning {
                HavenLog.relay("cloudflared: DERP tunnel exited before printing a URL")
                derpProcess = nil
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        HavenLog.relay("cloudflared: timed out waiting for DERP trycloudflare URL")
        stopDerpOnly()
        return nil
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private func stopDerpOnly() {
        let derp = derpProcess
        derpProcess = nil
        derpPublicURL = nil
        // Drop DERP pid from the persisted set while keeping main.
        var keep: [Int32] = []
        if let p = process, p.isRunning { keep.append(p.processIdentifier) }
        persistTrackedPids(keep)
        let keepSet = Set(keep)
        DispatchQueue.global(qos: .userInitiated).async {
            Self.hardStopProcess(derp)
            Self.killOrphanCloudflareds(except: keepSet)
        }
    }

    private func attachDerp(proc: Process, ready: ReadyBox) -> Bool {
        let logURL = Self.prepareLogFile(name: "cloudflared-derp.log")
        derpLogPath = logURL.path
        Self.appendLogFile(logURL, line: "── spawn DERP dual tunnel \(ISO8601DateFormatter().string(from: Date())) ──")
        // Official file log + pipe tee (URL scrape still needs the pipe).
        var args = proc.arguments ?? []
        if !args.contains("--logfile") {
            args.insert(contentsOf: ["--logfile", logURL.path, "--loglevel", "info"], at: 0)
            proc.arguments = args
        }
        Self.applyTestLauncher(proc)
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = FileHandle.nullDevice
        // @Sendable: `readabilityHandler` is @Sendable, and assigning a plain closure to it converts
        // a non-Sendable function value — a data-race warning today, an error under Swift 6.
        // Declaring the intent here is honest: this closure IS called from the reader's own thread.
        let onData: @Sendable (FileHandle) -> Void = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            // Append — cloudflared often splits the trycloudflare line across pipe reads.
            ready.appendLog(chunk)
            Self.appendLogFile(logURL, text: chunk)
            if let url = ready.url ?? Self.extractTrycloudflareURL(ready.logText) {
                ready.url = url
            }
        }
        out.fileHandleForReading.readabilityHandler = onData
        err.fileHandleForReading.readabilityHandler = onData
        do {
            try proc.run()
            derpProcess = proc
            HavenLog.relay("cloudflared: DERP log → \(logURL.path)")
            return true
        } catch {
            HavenLog.relay("cloudflared: DERP spawn failed \(error.localizedDescription)")
            return false
        }
    }

    private func startQuick(port: UInt16) async -> String? {
        guard let bin = Self.findBinary() else {
            HavenLog.relay("cloudflared: binary not found (bundle Helpers/ or PATH)")
            return nil
        }
        let local = "http://127.0.0.1:\(port)"
        lastLocalHTTP = local
        let logURL = Self.prepareLogFile(name: "cloudflared-main.log")
        mainLogPath = logURL.path
        Self.appendLogFile(
            logURL,
            line: "── spawn quick tunnel \(ISO8601DateFormatter().string(from: Date())) → \(local) ──"
        )
        let proc = Process()
        proc.executableURL = bin
        // --logfile is a global flag; put it before `tunnel` so cloudflared always writes disk logs.
        proc.arguments = [
            "--logfile", logURL.path, "--loglevel", "info",
            "tunnel", "--url", local, "--no-autoupdate", "--protocol", "http2",
        ]
        let ready = ReadyBox()
        guard attach(proc: proc, ready: ready, mode: .quick, teeLog: logURL) else { return nil }
        HavenLog.relay("cloudflared: main log → \(logURL.path)")

        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            // Re-scan buffered log each tick in case the URL landed between handler calls.
            if ready.url == nil, let u = Self.extractTrycloudflareURL(ready.logText) {
                ready.url = u
            }
            if let url = ready.url {
                publicURL = url
                rememberPid(proc.processIdentifier)
                HavenLog.relay("cloudflared: quick tunnel \(url) → \(local)")
                // Diagnose system DNS vs DoH — many home routers NXDOMAIN free trycloudflare
                // hostnames over UDP while the connector is fine (DoH still resolves).
                await assessFreeTunnelDNS(publicURL: url)
                // Wait until local origin answers through the public URL (or 12s).
                // Without this, UI can show a trycloudflare host that still 530s.
                let live = await Self.waitPublicPathProxy(url: url, timeout: 12)
                if !live {
                    if freeTunnelDNSBroken {
                        HavenLog.relay(
                            "cloudflared: public \(url) unreachable via system DNS (NXDOMAIN) — "
                                + "tunnel process is up; use Custom domain/Manual or fix router DNS"
                        )
                    } else {
                        HavenLog.relay(
                            "cloudflared: public \(url) not serving path-proxy yet "
                                + "(will keep tunnel; health watch may recover)"
                        )
                    }
                }
                return url
            }
            if !proc.isRunning {
                HavenLog.relay("cloudflared: exited before printing a URL")
                process = nil
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        HavenLog.relay("cloudflared: timed out waiting for trycloudflare URL; log tail=\(ready.logText.suffix(400))")
        await stopFully()
        return nil
    }

    /// Re-probe a hostname we flagged, and clear the flag as soon as it resolves or its URL answers.
    /// Backs off from 15s to a minute over ~10 minutes, then stops: past that it really is the network.
    private func scheduleFreeTunnelDNSRecheck(host: String, url: String) {
        dnsRecheck?.cancel()
        dnsRecheck = Task { [weak self] in
            var delay: UInt64 = 15
            var elapsed: TimeInterval = 0
            while elapsed < 600 {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                if Task.isCancelled { return }
                elapsed += Double(delay)
                // `||` short-circuits through an autoclosure, which cannot carry an await — spell
                // the two probes out so the cheap one still runs first.
                var ok = await Task.detached(priority: .utility) { Self.systemResolves(host: host) }.value
                if !ok {
                    ok = await Self.quickPublicProbe(url.hasSuffix("/") ? url : url + "/")
                }
                guard let self else { return }
                if ok {
                    await MainActor.run {
                        guard self.freeTunnelDNSBroken else { return }
                        self.freeTunnelDNSBroken = false
                        self.freeTunnelDNSNote = nil
                        HavenLog.relay("cloudflared: \(host) resolves now — clearing the DNS notice")
                        self.objectWillChange.send()
                    }
                    return
                }
                delay = min(delay * 2, 60)
            }
        }
    }

    /// System getaddrinfo vs Cloudflare DoH for a free hostname. Sets `freeTunnelDNSBroken`.
    /// Free trycloudflare DNS often lags mint by a few seconds — we poll DoH before calling it dead.
    func assessFreeTunnelDNS(publicURL url: String) async {
        guard !HavenNet.offline else { return }   // HAVEN_NO_NET: no resolver probe, no DoH lookup
        guard url.contains("trycloudflare.com"),
              let host = URL(string: url)?.host, !host.isEmpty else {
            freeTunnelDNSBroken = false
            freeTunnelDNSNote = nil
            return
        }
        let dnsURL = Self.prepareLogFile(name: "cloudflared-dns.log")
        dnsLogPath = dnsURL.path
        Self.appendLogFile(
            dnsURL,
            line: "\(ISO8601DateFormatter().string(from: Date())) assess start host=\(host) resolver=\(Self.primaryDNSHint())"
        )

        // Poll up to ~15s: free hostnames are often NXDOMAIN for a short window after mint.
        var systemOK = false
        var dohIPs: [String] = []
        let deadline = Date().addingTimeInterval(15)
        var attempt = 0
        while Date() < deadline {
            attempt += 1
            systemOK = await Task.detached(priority: .utility) {
                Self.systemResolves(host: host)
            }.value
            dohIPs = await Task.detached(priority: .utility) {
                Self.dohResolveA(host: host)
            }.value
            Self.appendLogFile(
                dnsURL,
                line: "\(ISO8601DateFormatter().string(from: Date())) attempt=\(attempt) system=\(systemOK) doh=\(dohIPs.isEmpty ? "miss" : dohIPs.joined(separator: ","))"
            )
            if systemOK {
                freeTunnelDNSBroken = false
                freeTunnelDNSNote = nil
                HavenLog.relay("cloudflared: system DNS resolves \(host) (attempt \(attempt))")
                objectWillChange.send()
                return
            }
            // DoH answering is NOT evidence the system path is filtered — it only proves the name
            // exists. The overwhelmingly common reason the system resolver says NXDOMAIN here is a
            // NEGATIVE CACHE entry: something looked the hostname up moments before cloudflared
            // minted it, mDNSResponder cached the miss for its TTL, and Cloudflare's own DoH answers
            // instantly because it never had that cache. Breaking out of the poll on the first DoH
            // hit turned that ordinary race into a permanent "your DNS is broken" verdict — which is
            // exactly why the same URL then loads in Safari every single time. Keep polling.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        if systemOK {
            freeTunnelDNSBroken = false
            freeTunnelDNSNote = nil
            return
        }
        // Last word goes to an actual HTTPS fetch of the tunnel URL, because that is literally what a
        // peer does. If it answers, the name resolved — whatever `getaddrinfo` said a second ago is
        // stale, and telling the user their network is broken would be false.
        if await Self.quickPublicProbe(url.hasSuffix("/") ? url : url + "/") {
            freeTunnelDNSBroken = false
            freeTunnelDNSNote = nil
            HavenLog.relay("cloudflared: \(host) fetched over HTTPS despite a system-resolver miss — not flagging DNS")
            Self.appendLogFile(
                dnsURL,
                line: "\(ISO8601DateFormatter().string(from: Date())) RESULT HTTPS_OK_despite_system_miss host=\(host)"
            )
            objectWillChange.send()
            return
        }
        freeTunnelDNSBroken = true
        if !dohIPs.isEmpty {
            freeTunnelDNSNote =
                "This Mac's resolver hasn't picked up \(host) yet — encrypted DNS (DoH) already has it, "
                + "and an HTTPS fetch didn't answer either. Usually this clears on its own within a "
                + "minute or two (a fresh hostname your resolver looked up just before it existed, and "
                + "cached the miss). We'll keep checking and this notice will disappear by itself. "
                + "If it sticks around, your DNS (\(Self.primaryDNSHint())) may be filtering free "
                + "Cloudflare tunnels: System Settings → Network → DNS → 1.1.1.1 / 1.0.0.1, or switch "
                + "the front door to Custom domain / Manual. Logs: Application Support/Haven/logs/"
            HavenLog.relay(
                "cloudflared: DNS BROKEN for free tunnel — system NXDOMAIN, DoH OK (\(dohIPs.joined(separator: ","))) host=\(host)"
            )
            Self.appendLogFile(
                dnsURL,
                line: "\(ISO8601DateFormatter().string(from: Date())) RESULT NXDOMAIN_system DoH_OK host=\(host) ips=\(dohIPs.joined(separator: ",")) resolver=\(Self.primaryDNSHint())"
            )
        } else {
            freeTunnelDNSNote =
                "Cannot resolve \(host) via system DNS or DoH after ~15s. Free trycloudflare DNS may be blocked, "
                + "or the hostname never propagated. See cloudflared-main.log + cloudflared-dns.log. "
                + "Prefer Custom domain / Manual for a stable front door."
            HavenLog.relay("cloudflared: free hostname \(host) resolves nowhere after retries (system+DoH miss)")
            Self.appendLogFile(
                dnsURL,
                line: "\(ISO8601DateFormatter().string(from: Date())) RESULT DEAD host=\(host) system+DoH miss after \(attempt) attempts resolver=\(Self.primaryDNSHint())"
            )
        }
        objectWillChange.send()
        // The verdict above is a SNAPSHOT, and the usual cause of it (a negative-cached lookup from
        // just before the hostname existed) expires on its own. Nothing used to re-evaluate it, so a
        // transient miss painted a permanent scary banner while the URL worked everywhere else. Keep
        // checking quietly in the background and take the notice down the moment it is wrong.
        scheduleFreeTunnelDNSRecheck(host: host, url: url)
    }

    /// Best-effort primary DNS server for the warning string.
    nonisolated private static func primaryDNSHint() -> String {
        // resolv.conf is not always authoritative on macOS but is a useful hint.
        if let text = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("nameserver ") {
                    return String(t.dropFirst("nameserver ".count))
                }
            }
        }
        return "router DNS"
    }

    /// True if getaddrinfo can resolve `host` (what Safari / URLSession use).
    nonisolated private static func systemResolves(host: String) -> Bool {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let err = getaddrinfo(host, "443", &hints, &res)
        if let res { freeaddrinfo(res) }
        return err == 0
    }

    /// Resolve A records via Cloudflare DNS-over-HTTPS (bypasses broken router UDP DNS).
    nonisolated private static func dohResolveA(host: String) -> [String] {
        guard let url = URL(string: "https://1.1.1.1/dns-query?name=\(host)&type=A") else { return [] }
        var req = URLRequest(url: url)
        req.setValue("application/dns-json", forHTTPHeaderField: "accept")
        req.timeoutInterval = 5
        let sem = DispatchSemaphore(value: 0)
        var ips: [String] = []
        let task = HavenHTTP.session.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = obj["Answer"] as? [[String: Any]] else { return }
            for a in answers {
                if let t = a["type"] as? Int, t == 1, let ip = a["data"] as? String {
                    ips.append(ip)
                }
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 6)
        return ips
    }

    /// Probe that the free public origin reaches our path proxy (or at least answers HTTP).
    nonisolated private static func waitPublicPathProxy(url: String, timeout: TimeInterval) async -> Bool {
        // NO resolver pre-check. It used to bail here when `getaddrinfo` missed — which made the
        // verdict self-fulfilling: a stale negative cache meant we refused to attempt the one probe
        // that would have disproved it, and the tunnel got written off while Safari loaded the same
        // URL fine. Each probe below is bounded at 4s, so trying costs a timeout at worst.
        let deadline = Date().addingTimeInterval(timeout)
        let probe = url.hasSuffix("/") ? url : url + "/"
        while Date() < deadline {
            if await Self.quickPublicProbe(probe) { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    nonisolated private static func quickPublicProbe(_ url: String) async -> Bool {
        guard let u = URL(string: url) else { return false }
        // Deliberately NO `systemResolves` pre-check — see `waitPublicPathProxy`. URLSession does its
        // own resolution and the 4s timeout below bounds the cost of being wrong.
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 530 || http.statusCode == 502 || http.statusCode == 503 {
                return false
            }
            if let body = String(data: data, encoding: .utf8) {
                if body.contains("haven-path-proxy") || body.contains("haven") { return true }
                // Any non-edge-error HTTP from trycloudflare means the tunnel is up.
                if !body.contains("Error 1033") { return http.statusCode > 0 && http.statusCode < 600 }
            }
            return http.statusCode > 0
        } catch {
            return false
        }
    }

    private func startNamed(token: String, publicURL domain: String) async -> String? {
        guard let bin = Self.findBinary() else {
            HavenLog.relay("cloudflared: binary not found (bundle Helpers/ or PATH)")
            return nil
        }
        // Named tunnels should point at the path proxy when available; operator configures origin
        // in the Zero Trust UI (prefer http://127.0.0.1:8675).
        lastLocalHTTP = "http://127.0.0.1:8675"
        let logURL = Self.prepareLogFile(name: "cloudflared-main.log")
        mainLogPath = logURL.path
        Self.appendLogFile(
            logURL,
            line: "── spawn named tunnel \(ISO8601DateFormatter().string(from: Date())) domain=\(domain) ──"
        )
        let proc = Process()
        proc.executableURL = bin
        // The token rides the environment (cloudflared reads TUNNEL_TOKEN for `tunnel run`), never
        // argv: any local process can read another's command line with `ps`.
        proc.arguments = [
            "--logfile", logURL.path, "--loglevel", "info",
            "tunnel", "--no-autoupdate", "--protocol", "http2",
            "run",
        ]
        var env = ProcessInfo.processInfo.environment
        env["TUNNEL_TOKEN"] = token
        proc.environment = env
        let ready = ReadyBox()
        guard attach(proc: proc, ready: ready, mode: .named, teeLog: logURL) else { return nil }
        HavenLog.relay("cloudflared: named log → \(logURL.path)")

        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            if ready.namedReady || (ready.url != nil) {
                self.publicURL = domain
                rememberPid(proc.processIdentifier)
                HavenLog.relay("cloudflared: named tunnel \(domain)")
                return domain
            }
            if !proc.isRunning {
                HavenLog.relay("cloudflared: named tunnel exited early — check token / dashboard origin http://127.0.0.1:8675")
                process = nil
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        // Soft accept if still running (log wording varies by cloudflared version).
        if proc.isRunning {
            self.publicURL = domain
            rememberPid(proc.processIdentifier)
            HavenLog.relay("cloudflared: named tunnel assumed up \(domain)")
            return domain
        }
        HavenLog.relay("cloudflared: named tunnel failed to register")
        await stopFully()
        return nil
    }

    enum Mode { case quick, named }

    /// Tests only: re-point `proc` at `/bin/sh` with the stand-in script as its first argument.
    private static func applyTestLauncher(_ proc: Process) {
        #if DEBUG
        guard testRunViaShell, let script = proc.executableURL else { return }
        proc.arguments = [script.path] + (proc.arguments ?? [])
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        #endif
    }

    func attach(proc: Process, ready: ReadyBox, mode: Mode, teeLog: URL? = nil) -> Bool {
        Self.applyTestLauncher(proc)
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = FileHandle.nullDevice
        // @Sendable: `readabilityHandler` is @Sendable, and assigning a plain closure to it converts
        // a non-Sendable function value — a data-race warning today, an error under Swift 6.
        // Declaring the intent here is honest: this closure IS called from the reader's own thread.
        let onData: @Sendable (FileHandle) -> Void = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            // Buffer chunks — trycloudflare URL often arrives split across pipe reads.
            ready.appendLog(chunk)
            if let teeLog {
                Self.appendLogFile(teeLog, text: chunk)
            }
            switch mode {
            case .quick:
                if let url = Self.extractTrycloudflareURL(ready.logText) { ready.url = url }
            case .named:
                let l = ready.logText.lowercased()
                if l.contains("registered tunnel connection")
                    || l.contains("connection registered")
                    || l.contains("connindex=")
                    || (l.contains("tunnel") && l.contains("connected")) {
                    ready.namedReady = true
                }
            }
        }
        out.fileHandleForReading.readabilityHandler = onData
        err.fileHandleForReading.readabilityHandler = onData
        do {
            try proc.run()
        } catch {
            HavenLog.relay("cloudflared: spawn failed: \(error.localizedDescription)")
            return false
        }
        process = proc
        return true
    }

    /// Rotate if huge, truncate-create, return path for a named log under logs/.
    nonisolated static func prepareLogFile(name: String) -> URL {
        let dir = logsDirectory()
        let url = dir.appendingPathComponent(name)
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > 2_000_000 {
            let bak = dir.appendingPathComponent(name + ".1")
            try? fm.removeItem(at: bak)
            try? fm.moveItem(at: url, to: bak)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        return url
    }

    nonisolated static func appendLogFile(_ url: URL, line: String) {
        appendLogFile(url, text: line.hasSuffix("\n") ? line : line + "\n")
    }

    nonisolated static func appendLogFile(_ url: URL, text: String) {
        guard let data = text.data(using: .utf8) else { return }
        guard let fh = try? FileHandle(forWritingTo: url) else {
            // Create if missing (race with prepare).
            FileManager.default.createFile(atPath: url.path, contents: data)
            return
        }
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: data)
    }

    /// Terminate → brief wait → SIGKILL by PID only.
    ///
    /// **Never** assign `standardOutput` / `standardError` after `run()` — Foundation's
    /// NOCOPY_SETTER throws and aborts the whole app (crash we hit on stopFully/health recover).
    /// Call from a background queue (blocks up to ~1.5s).
    nonisolated static func hardStopProcess(_ proc: Process?) {
        guard let proc else { return }
        let pid = proc.processIdentifier
        guard pid > 1 else { return }

        // Drop readability handlers so we don't process pipe data during teardown.
        // Do NOT nil out standardOutput/standardError — that throws after launch.
        if let out = proc.standardOutput as? Pipe {
            out.fileHandleForReading.readabilityHandler = nil
        }
        if let err = proc.standardError as? Pipe {
            err.fileHandleForReading.readabilityHandler = nil
        }

        // PID signals only — Process is not safe to poke across queues after run().
        if kill(pid, 0) == 0 {
            kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.0)
            while kill(pid, 0) == 0 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
            // Non-blocking reap; do not waitpid(…, 0) forever if process group reparented.
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }
    }

    private func rememberPid(_ pid: Int32) {
        guard pid > 1 else { return }
        var pids = loadTrackedPids()
        if !pids.contains(pid) { pids.append(pid) }
        persistTrackedPids(pids)
    }

    private func loadTrackedPids() -> [Int32] {
        (UserDefaults.standard.array(forKey: pidDefaultsKey) as? [Int] ?? []).map { Int32($0) }
    }

    private func persistTrackedPids(_ pids: [Int32]) {
        UserDefaults.standard.set(pids.map { Int($0) }, forKey: pidDefaultsKey)
    }

    /// Kill every cloudflared this install spawned that is not a live connector: the `ps` scan
    /// (our helper binary + our logs dir, see `CloudflaredOrphans`), or the persisted PIDs when
    /// `ps` is unavailable. Safe to call often; skips PIDs in `except` and whatever connectors are
    /// currently tracked. Prefer a background queue — may briefly sleep while reaping.
    nonisolated static func killOrphanCloudflareds(except: Set<Int32>) {
        let key = "haven.relay.cloudflaredPids"
        let keep = except.union(CloudflaredChildGuard.livePids())
        defer { UserDefaults.standard.set(keep.map { Int($0) }, forKey: key) }
        guard let bin = findBinary()?.path else { return }
        let saved = (UserDefaults.standard.array(forKey: key) as? [Int] ?? []).map { Int32($0) }
        let targets = CloudflaredOrphans.sweepTargets(
            psOutput: processListing(),
            saved: saved,
            binaryPath: bin,
            logsDir: logsDirectory().path,
            except: keep,
            selfPid: getpid(),
            executablePath: executablePath(of:)
        )
        guard !targets.isEmpty else { return }
        for pid in targets {
            // HavenLog is MainActor — print via NSLog so we can call from any queue.
            NSLog("haven cloudflared: killing orphan pid=%d", pid)
            kill(pid, SIGTERM)
        }
        Thread.sleep(forTimeInterval: 0.35)
        for pid in targets where kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }
    }

    /// `ps -ax -ww -o pid= -o command=`, or nil when it cannot run. `-ww`: never truncate the
    /// command — the `--logfile` argument the ownership check needs sits past column 132.
    nonisolated private static func processListing() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-ax", "-ww", "-o", "pid=", "-o", "command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated private static func executablePath(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    // MARK: - App lifecycle

    private var lifecycleGuardsInstalled = false

    /// Call once from `applicationDidFinishLaunching`, before the relay can start a tunnel:
    /// 1. sweeps a stale cloudflared left by a previous run (quit/crash/force-quit) — synchronous,
    ///    so it can never race the connector this launch is about to spawn;
    /// 2. tears every connector down on `NSApplication.willTerminateNotification`;
    /// 3. installs crash/termination signal handlers that SIGKILL tracked connectors before the
    ///    process dies. macOS has no parent-death signal, so a SIGKILL'd app (Force Quit, jetsam)
    ///    still leaves one behind — step 1 on the next launch is the backstop for that.
    func installLifecycleGuards() {
        guard !lifecycleGuardsInstalled else { return }
        lifecycleGuardsInstalled = true
        Self.killOrphanCloudflareds(except: [])
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            Self.terminateAllForAppExit()
        }
        CloudflaredChildGuard.installSignalHandlers()
    }

    /// Synchronous teardown for app exit: SIGTERM every tracked connector and owned orphan, give
    /// them ~1s, then SIGKILL. Blocks — the process is about to exit, nothing else needs main.
    nonisolated static func terminateAllForAppExit() {
        var targets = CloudflaredChildGuard.livePids()
        if let bin = findBinary()?.path, let listing = processListing() {
            targets.formUnion(CloudflaredOrphans.sweepTargets(
                psOutput: listing, saved: [], binaryPath: bin, logsDir: logsDirectory().path,
                except: [], selfPid: getpid(), executablePath: { _ in nil }
            ))
        }
        guard !targets.isEmpty else { return }
        NSLog("haven cloudflared: app terminating — stopping pids=%@", targets.map(String.init).joined(separator: ","))
        for pid in targets { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline, targets.contains(where: { kill($0, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        for pid in targets where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        for pid in targets {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }
        CloudflaredChildGuard.clearAll()
        UserDefaults.standard.removeObject(forKey: "haven.relay.cloudflaredPids")
    }

    nonisolated private static func findBinary() -> URL? {
        #if DEBUG
        if let stand = testBinary { return stand }
        #endif
        let name = "cloudflared"
        if let helpers = Bundle.main.privateFrameworksURL?
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers")
            .appendingPathComponent(name),
           FileManager.default.isExecutableFile(atPath: helpers.path) {
            return helpers
        }
        let helpers2 = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/\(name)")
        if FileManager.default.isExecutableFile(atPath: helpers2.path) {
            return helpers2
        }
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent(name),
           FileManager.default.isExecutableFile(atPath: exe.path) {
            return exe
        }
        #if DEBUG
        // Developer convenience only: a release build runs the signed helper it ships with, never
        // whatever `cloudflared` happens to be first on PATH.
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin"
        for dir in path.split(separator: ":") {
            let p = URL(fileURLWithPath: String(dir)).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p.path) { return p }
        }
        #endif
        return nil
    }

    /// nonisolated: a pure string scan over its argument, touching no instance or actor state — and
    /// it is called from the process's stdout/stderr reader closures, which are @Sendable and run on
    /// the reader's own thread. Inheriting @MainActor from the enclosing type was never meaningful
    /// here; it just made those call sites illegal once the closures were typed honestly.
    nonisolated static func extractTrycloudflareURL(_ text: String) -> String? {
        // Prefer an explicit trycloudflare host; scan every https:// occurrence (log lines
        // often include other URLs first).
        var search = text.startIndex..<text.endIndex
        while let r = text.range(of: "https://", range: search) {
            var s = String(text[r.lowerBound...])
            if let end = s.firstIndex(where: {
                $0.isWhitespace || $0 == "|" || $0 == "\"" || $0 == "'" || $0 == "]" || $0 == ")"
            }) {
                s = String(s[..<end])
            }
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: ".,;)]}"))
            if s.contains("trycloudflare.com") {
                // Strip any trailing path so we announce origin only.
                if let schemeHost = URL(string: s), let host = schemeHost.host, host.contains("trycloudflare.com") {
                    return "https://\(host)"
                }
                return s
            }
            search = r.upperBound..<text.endIndex
        }
        return nil
    }

    final class ReadyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _url: String?
        private var _named = false
        private var _log = ""
        var url: String? {
            get { lock.lock(); defer { lock.unlock() }; return _url }
            set { lock.lock(); _url = newValue; lock.unlock() }
        }
        var namedReady: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _named }
            set { lock.lock(); _named = newValue; lock.unlock() }
        }
        var logText: String {
            lock.lock(); defer { lock.unlock() }; return _log
        }
        func appendLog(_ chunk: String) {
            lock.lock()
            _log.append(chunk)
            // Cap so a long-lived tunnel log cannot grow without bound.
            if _log.count > 64_000 {
                _log = String(_log.suffix(32_000))
            }
            lock.unlock()
        }
    }
    #endif

    /// `https://host` with no trailing slash; accepts bare hostnames. Available on all platforms
    /// so Manual front door can announce a stable URL even where we cannot spawn cloudflared.
    static func normalizePublicURL(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t.removeLast() }
        guard !t.isEmpty else { return nil }
        if !t.hasPrefix("http://") && !t.hasPrefix("https://") {
            t = "https://\(t)"
        }
        let afterScheme = t.split(separator: "://", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        let hostOnly = afterScheme.split(separator: "/").first.map(String.init) ?? ""
        guard hostOnly.contains(".") else { return nil }
        return t
    }
}

#if os(macOS)
/// PIDs of the live cloudflared connectors, in storage a signal handler may read.
///
/// `CloudflaredTunnel.process` / `derpProcess` mirror themselves here on every assignment. The
/// crash handlers SIGKILL whatever is here and then let the original signal take the process down,
/// so a crashing Haven does not leave a tunnel serving a dead relay. Only async-signal-safe calls
/// (`kill`, `sigaction`, `raise`) happen inside the handler; the storage is plain C memory.
enum CloudflaredChildGuard {
    private static let slotCount = 2
    nonisolated(unsafe) private static let pids: UnsafeMutablePointer<pid_t> = {
        let p = UnsafeMutablePointer<pid_t>.allocate(capacity: slotCount)
        p.initialize(repeating: 0, count: slotCount)
        return p
    }()
    nonisolated(unsafe) private static let previous: UnsafeMutablePointer<sigaction> = {
        let p = UnsafeMutablePointer<sigaction>.allocate(capacity: Int(NSIG))
        p.initialize(repeating: sigaction(), count: Int(NSIG))
        return p
    }()
    nonisolated(unsafe) private static var installed = false

    /// Crash signals plus the polite ones that end a process without `willTerminate`.
    private static let signals: [Int32] = [
        SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGSYS,
        SIGTERM, SIGINT, SIGHUP, SIGQUIT,
    ]

    static func set(slot: Int, pid: Int32) {
        guard slot >= 0, slot < slotCount else { return }
        pids[slot] = pid > 1 ? pid : 0
    }

    static func clearAll() {
        for i in 0..<slotCount { pids[i] = 0 }
    }

    static func livePids() -> Set<Int32> {
        var out = Set<Int32>()
        for i in 0..<slotCount where pids[i] > 1 { out.insert(pids[i]) }
        return out
    }

    /// Install once. Only signals still at their default disposition are taken over — an ignored
    /// signal or another component's handler is left alone.
    static func installSignalHandlers() {
        guard !installed else { return }
        installed = true
        for sig in signals {
            var current = sigaction()
            guard sigaction(sig, nil, &current) == 0,
                  current.__sigaction_u.__sa_handler == nil   // SIG_DFL
            else { continue }
            previous[Int(sig)] = current
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { sig in
                for i in 0..<CloudflaredChildGuard.slotCount {
                    let pid = CloudflaredChildGuard.pids[i]
                    if pid > 1 { kill(pid, SIGKILL) }
                }
                // Restore the default and re-deliver: the process still dies of the original
                // signal (crash reports and exit status unchanged). The signal is blocked while
                // this handler runs, so it lands as soon as the handler returns.
                var prior = CloudflaredChildGuard.previous[Int(sig)]
                sigaction(sig, &prior, nil)
                raise(sig)
            }
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(sig, &action, nil)
        }
    }
}
#endif

/// Keychain home of the Cloudflare tunnel token (see `CloudflaredTunnel.tunnelToken`).
enum TunnelTokenStore {
    static let legacyDefaultsKey = "haven.relay.cfTunnelToken"
    private static let service = "com.blaineam.kith"
    private static let account = "haven.relay.cf-tunnel-token"

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }

    enum Read: Equatable { case found(String), notFound, error }

    static func read() -> Read {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            guard let d = item as? Data, let s = String(data: d, encoding: .utf8) else { return .error }
            return .found(s)
        case errSecItemNotFound: return .notFound
        default: return .error
        }
    }

    @discardableResult
    static func write(_ token: String) -> Bool {
        SecItemDelete(query() as CFDictionary)
        guard !token.isEmpty else { return true }
        var add = query()
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// The stored token ("" when none). Migrates a legacy plist value into the Keychain, deleting the
    /// plist copy only once the Keychain copy reads back identical. A Keychain error never loses the
    /// legacy value.
    static func load() -> String {
        let d = UserDefaults.standard
        let legacy = (d.string(forKey: legacyDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch read() {
        case .found(let t):
            if !legacy.isEmpty { d.removeObject(forKey: legacyDefaultsKey) }   // already migrated
            return t
        case .notFound:
            guard !legacy.isEmpty else { return "" }
            if write(legacy), read() == .found(legacy) { d.removeObject(forKey: legacyDefaultsKey) }
            return legacy
        case .error:
            return legacy
        }
    }

    /// Store (or clear, with "") the token. The legacy plist copy is always removed; if the Keychain
    /// refuses the write, DEBUG builds (unsigned test hosts) keep it in the plist, release builds
    /// keep it in memory for this session only.
    static func save(_ token: String) {
        let d = UserDefaults.standard
        let ok = write(token)
        d.removeObject(forKey: legacyDefaultsKey)
        #if DEBUG
        if !ok, !token.isEmpty { d.set(token, forKey: legacyDefaultsKey) }
        #else
        if !ok { HavenLog.relay("cloudflared: Keychain refused the tunnel token — kept for this session only") }
        #endif
    }
}

import Foundation
import AVFoundation
import VideoToolbox
import CoreVideo
import WebRTC
import CryptoKit

/// Real call media over the `/webrtc/hairpin` WebSocket — the TCP/TLS path that free Cloudflare
/// tunnels front (WSS is an HTTPS upgrade; only UDP TURN is impossible over the tunnel). When
/// WebRTC's own ICE can't pair two hard-NAT peers, this relays the media itself so a call still
/// carries audio and video with ZERO router configuration.
///
/// It is a PARALLEL pipeline to WebRTC, not a plug-in to it: WebRTC owns its capture/render and
/// exposes no PCM tap, so audio runs on a dedicated `AVAudioEngine` (voice-processing I/O for
/// hardware AEC/AGC/NS — the remote is played through the same engine so it's the echo
/// reference). Video reuses WebRTC's capture (a renderer tapped off the local track) and its
/// render (decoded frames injected into an `RTCVideoSource` whose track the existing call UI
/// draws), so only the transit hops onto the WebSocket.
///
/// Wire frame (opaque to the relay, which bipipes bytes): `[type u8][seq u16 BE][ptsMs u32 BE]`
/// then the payload. Real-time: loss is dropped, never retried — a retry only adds latency.
@MainActor
final class CallMediaBridge {
    static let shared = CallMediaBridge()

    enum FrameType: UInt8 { case audio = 1, videoKey = 2, videoDelta = 3 }

    /// Remotes we are actively relaying to/from (ICE failed for these peers).
    private(set) var activePeers: Set<String> = []
    /// Per-peer sealing state for relayed frames (see HairpinMediaCrypto).
    private var sealers: [String: HairpinMediaCrypto.Sealer] = [:]
    private var openers: [String: HairpinMediaCrypto.Opener] = [:]
    #if DEBUG
    /// Tests only: peers attached through `qaAttachPeer`, which send plain frames to the tap.
    private var qaPlainPeers: Set<String> = []
    #endif

    /// Seal `plain` (header + payload) for `remote` and put it on the relay. A peer with no key gets nothing.
    private func relaySend(_ plain: Data, to remote: String) {
        #if DEBUG
        if qaPlainPeers.contains(remote) { CallHairpin.shared.send(remote: remote, plain); return }
        #endif
        guard let sealer = sealers[remote], plain.count >= HairpinMediaCrypto.headerBytes,
              let wire = sealer.seal(header: plain.prefix(HairpinMediaCrypto.headerBytes),
                                     payload: plain.dropFirst(HairpinMediaCrypto.headerBytes)) else { return }
        CallHairpin.shared.send(remote: remote, wire)
    }
    private var audioSeq: UInt16 = 0
    private var videoSeq: UInt16 = 0

    // Audio: one engine so voice-processing AEC sees remote playout as its echo reference.
    private var audioEngine: AVAudioEngine?
    /// Paces silent uplink frames while the relay runs WITHOUT a microphone (see startListenOnlyAudio).
    private var silenceTimer: Timer?
    /// When the microphone last produced a captured buffer (written on the tap's audio thread).
    private let lastCapture = CaptureClock()
    private var playerNode: AVAudioPlayerNode?
    private let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                           channels: 1, interleaved: true)!
    private var captureConverter: AVAudioConverter?
    private var playbackConverter: AVAudioConverter?
    private var jitter = JitterBuffer()

    // Video encode (VideoToolbox H.264) fed by a renderer on the local WebRTC track.
    private var encoder: VTCompressionSession?
    private var localRenderer: LocalFrameTap?
    private weak var localTrack: RTCVideoTrack?

    // Video decode → inject into an RTCVideoSource per remote so the call UI renders it.
    fileprivate struct Decoder { let session: VTDecompressionSession; let fmt: CMVideoFormatDescription }
    private var decoders: [String: Decoder] = [:]
    private var remoteSources: [String: RTCVideoSource] = [:]
    private var remoteTracks: [String: RTCVideoTrack] = [:]

    /// Last time a relay frame arrived from each peer. The ICE disconnect watchdog deliberately
    /// never drops a peer we are relaying (ICE sits failed BECAUSE we relayed), so without this a
    /// relayed call whose far end simply vanished — no hangup frame — would stay "connected"
    /// forever. This is the relay's own liveness signal.
    private var lastInboundAt: [String: Date] = [:]

    /// Seconds since we last heard anything from `remote` over the relay, or nil if it is not being
    /// relayed / has never been heard from.
    func silenceSecs(for remote: String) -> TimeInterval? {
        guard activePeers.contains(remote) else { return nil }
        guard let t = lastInboundAt[remote] else { return nil }
        return Date().timeIntervalSince(t)
    }

    private init() {}

    // MARK: - Lifecycle

    /// Begin relaying media to `remote` over the hairpin (called when its ICE path fails). Starts
    /// the audio engine on first peer and mutes WebRTC's own (dead) audio so the two don't fight
    /// for the mic. Idempotent.
    func activate(remote: String, sessionId: String, me: String, localVideoTrack: RTCVideoTrack?,
                  keyHalves: (mine: Data, peer: Data?)) {
        // Media over the relay is sealed between the two peers. Without the peer's key half (an older
        // build that never sent one) there is no safe way to relay, so the call does not use it.
        guard let peerHalf = HairpinMediaCrypto.validHalf(keyHalves.peer),
              let myHalf = HairpinMediaCrypto.validHalf(keyHalves.mine) else {
            HavenLog.call("hairpin media: no key from \(remote.prefix(8)) — not relaying unencrypted")
            return
        }
        // Kept for the whole call, not per activation: the far side's counter check carries on across a
        // relay -> direct -> relay switch, so ours must carry on counting too.
        if sealers[remote] == nil {
            sealers[remote] = HairpinMediaCrypto.Sealer(key: HairpinMediaCrypto.key(
                sender: me, receiver: remote, sessionId: sessionId, myHex: me, myHalf: myHalf, peerHex: remote, peerHalf: peerHalf))
            openers[remote] = HairpinMediaCrypto.Opener(key: HairpinMediaCrypto.key(
                sender: remote, receiver: me, sessionId: sessionId, myHex: me, myHalf: myHalf, peerHex: remote, peerHalf: peerHalf))
        }
        CallHairpin.shared.onBinary = { [weak self] r, d in
            Task { @MainActor in
                guard let self, let plain = self.openers[r]?.open(d) else { return }   // forged, altered, replayed: dropped
                self.ingest(remote: r, frame: plain.header + plain.payload)
            }
        }
        CallHairpin.shared.open(sessionId: sessionId, me: me, remote: remote)
        guard activePeers.insert(remote).inserted else { return }
        HavenLog.call("hairpin media: activating relay for \(remote.prefix(8))")
        if activePeers.count == 1 {
            CallManager.shared.setNativeAudioSuspendedForHairpin(true)   // hand mic to our engine
            startAudio()
        }
        if let lt = localVideoTrack { attachLocalVideo(lt) }
    }

    /// Stop relaying to `remote` (its ICE recovered, or the peer left). Tears the engine down
    /// when the last relayed peer goes.
    func deactivate(remote: String) {
        guard activePeers.remove(remote) != nil else { return }
        lastInboundAt[remote] = nil
        HavenLog.call("hairpin media: deactivating relay for \(remote.prefix(8))")
        if let d = decoders.removeValue(forKey: remote) { VTDecompressionSessionInvalidate(d.session) }
        remoteTracks[remote] = nil
        remoteSources[remote] = nil
        if activePeers.isEmpty {
            // Not `stopAll`: the sealing counters must survive a relay -> direct -> relay switch within
            // the call. Restarting a sealer at counter 1 under the same key would reuse an AES-GCM nonce.
            stopRelay()
            CallManager.shared.setNativeAudioSuspendedForHairpin(false)   // give the mic back
        }
    }

    /// End of the call: stop relaying and forget the sealing keys and counters.
    func stopAll() {
        let wasActive = !activePeers.isEmpty
        activePeers.removeAll()
        sealers.removeAll(); openers.removeAll()
        stopRelay(wasActive: wasActive)
    }

    private func stopRelay(wasActive: Bool = false) {
        activePeers.removeAll()
        lastInboundAt.removeAll()
        stopAudio()
        if wasActive { CallManager.shared.setNativeAudioSuspendedForHairpin(false) }
        detachLocalVideo()
        for (_, d) in decoders { VTDecompressionSessionInvalidate(d.session) }
        decoders.removeAll(); remoteTracks.removeAll(); remoteSources.removeAll()
        CallHairpin.shared.onBinary = nil
    }

    /// The decoded remote video track for a peer, if the relay is producing one (the call UI
    /// falls back to this when WebRTC delivered no track for that peer).
    func remoteVideoTrack(_ remote: String) -> RTCVideoTrack? { remoteTracks[remote] }

    #if DEBUG
    /// Frames the relay decoded per peer + the latest frame size — the hairpin twin of WebRTC's
    /// inbound-rtp `framesDecoded`, which never counts relayed video.
    private var qaDecoded: [String: (frames: Int, width: Int, height: Int)] = [:]
    func qaDecodedStats(_ remote: String) -> (frames: Int, width: Int, height: Int)? { qaDecoded[remote] }
    /// Media bytes the relay delivered per peer — the hairpin twin of inbound-rtp `bytesReceived`.
    /// Kept for the whole call (not cleared on deactivate) so a dump never sees the count go backwards.
    private var qaInboundBytes: [String: (audio: Int, video: Int)] = [:]
    func qaHairpinInbound() -> [String: (audio: Int, video: Int, frames: Int)] {
        var out: [String: (audio: Int, video: Int, frames: Int)] = [:]
        for (r, b) in qaInboundBytes { out[r] = (b.audio, b.video, qaDecoded[r]?.frames ?? 0) }
        return out
    }
    func qaResetCallStats() { qaInboundBytes.removeAll(); qaDecoded.removeAll() }
    /// Tests only: count `remote` as relayed without opening a hairpin or starting the audio engine.
    func qaAttachPeer(_ remote: String) { activePeers.insert(remote); qaPlainPeers.insert(remote) }
    /// Tests only: give `remote` a sealer so a test can check that its counter outlives `deactivate`.
    func qaInstallSealer(_ remote: String, key: SymmetricKey) { sealers[remote] = HairpinMediaCrypto.Sealer(key: key) }
    func qaSealerKept(_ remote: String) -> Bool { sealers[remote] != nil }
    /// Tests only: the capture-side converter the full-duplex engine builds, without starting an engine.
    func qaInstallCaptureConverter(from format: AVAudioFormat) {
        captureConverter = AVAudioConverter(from: format, to: wireFormat)
    }
    #endif

    // MARK: - Audio

    /// How many times [startAudio] has deferred waiting for a usable input format.
    private var audioStartAttempts = 0

    /// The call's audio gate cleared (see CallAudioGate.swift): start the relay's engine if a relay
    /// is running and its audio was held back.
    func audioBecameAvailable() {
        guard !activePeers.isEmpty, audioEngine == nil else { return }
        startAudio()
    }

    #if DEBUG
    /// Hosted unit tests only: never start the relay's audio engines. A voice-processing engine started
    /// in the sandboxed test host (no microphone entitlement) can park the main thread on the audio HAL
    /// for minutes, and nothing in a test wants sound.
    nonisolated(unsafe) static var suppressAudioEngineForTests = false
    #endif

    private func startAudio() {
        #if DEBUG
        if Self.suppressAudioEngineForTests { return }
        #endif
        // `AVAudioEngine.start()` reaches RemoteIO, which ABORTS the process when the audio server
        // doesn't answer (a field crash: `AURemoteIO::Start` → `_ReportRPCTimeout`). Only start it
        // once the call's audio gate has seen the device answer; until then the relay carries video
        // only and `audioBecameAvailable` starts the engine later.
        guard CallManager.shared.callAudioAvailable else {
            HavenLog.call("hairpin audio: waiting for the audio gate — relaying video only for now")
            CallManager.shared.requestCallAudio(reason: "hairpin")
            return
        }
        // No microphone access (denied / restricted in Privacy settings) → the voice-processing I/O
        // unit can't open the input device and `engine.start()` throws -10875, which used to leave a
        // relayed call with NO audio in EITHER direction ("relaying video only"). The far end must
        // still be heard, so go listen-only instead of touching the input at all.
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        if micAuth == .denied || micAuth == .restricted {
            HavenLog.call("hairpin audio: microphone access \(micAuth == .denied ? "denied" : "restricted") — listen-only")
            startListenOnlyAudio()
            return
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode

        // The audio session must be LIVE before we ask the input node anything.
        //
        // `outputFormat(forBus:)` answers 0 Hz / 0 channels while the session is inactive, and
        // `installTap(onBus:format:)` reacts to that by raising an Objective-C exception —
        // "required condition is false: IsFormatSampleRateAndChannelCountValid(format)" — which no
        // Swift `try?` can catch, so it terminates the app outright. That is the crash on answering
        // a call: the hairpin activates its audio the moment media is needed, which is BEFORE
        // CallKit has activated the session, so the format it reads is empty.
        //
        // Ask for the session, then verify the format is real, and defer rather than proceed with a
        // format we already know is invalid.
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        // CallManager owns the category and the output route (speaker vs car/headset). Only set one
        // when it has not — re-asserting `.defaultToSpeaker` here pinned a CarPlay/Bluetooth call back
        // onto the loudspeaker.
        if session.category != .playAndRecord || session.mode != .voiceChat {
            try? session.setCategory(.playAndRecord, mode: .voiceChat,
                                     options: CallAudioRoute.categoryOptions(speaker: false))
        }
        try? session.setActive(true, options: [])
        #endif
        // Hardware echo cancellation / noise suppression / AGC — the same processing WebRTC uses.
        // Enabling it on the input also enables it on the output, so the player node below becomes
        // the echo reference. Without this a speaker call echoes badly.
        try? input.setVoiceProcessingEnabled(true)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: wireFormat)

        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            // Still not ready. Retry on a short bounded schedule instead of crashing or giving up:
            // CallKit usually activates the session within a few hundred ms of the answer.
            audioStartAttempts += 1
            guard audioStartAttempts <= 20 else {
                HavenLog.call("hairpin audio: input format never became valid — relaying video only")
                return
            }
            HavenLog.call("hairpin audio: input format not ready (\(hwFormat.sampleRate) Hz, \(hwFormat.channelCount) ch) — retry \(audioStartAttempts)/20")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, !self.activePeers.isEmpty, self.audioEngine == nil else { return }
                self.startAudio()
            }
            return
        }
        audioStartAttempts = 0
        captureConverter = AVAudioConverter(from: hwFormat, to: wireFormat)
        input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buf, _ in
            self?.onCapturedAudio(buf)
        }
        engine.prepare()
        do { try engine.start() } catch {
            // Typically -10875 (kAudioUnitErr_FailedInitialization) when the input device refused
            // this client — e.g. microphone access not granted. Don't drop the call's audio entirely:
            // play the far end through an output-only engine.
            HavenLog.call("hairpin audio engine start failed: \(error.localizedDescription) — falling back to listen-only")
            input.removeTap(onBus: 0)
            engine.stop()
            captureConverter = nil
            startListenOnlyAudio()
            return
        }
        player.play()
        audioEngine = engine
        playerNode = player
        jitter.reset()
        // An engine that STARTS is not proof the mic delivers anything: an input the OS silently
        // withholds (seen on the iOS simulator) runs the graph without ever calling the tap. Keep
        // the far end fed — silence fills in whenever capture has gone quiet (see startSilenceUplink).
        startSilenceUplink()
    }

    /// Output-only relay audio: the far end plays through a plain player → mixer graph (no input node,
    /// so no microphone and no voice-processing unit), and we send SILENCE upstream on a 60 ms cadence.
    /// The silence is not filler: it is what a muted WebRTC sender emits too, and the far end's relay
    /// liveness clock (`silenceSecs`, which ends a relayed call after 20 s of nothing) must keep seeing
    /// us while we are present but cannot talk.
    private func startListenOnlyAudio() {
        #if DEBUG
        if Self.suppressAudioEngineForTests { return }
        #endif
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: wireFormat)
        engine.prepare()
        do { try engine.start() } catch {
            HavenLog.call("hairpin audio: listen-only engine failed too: \(error.localizedDescription) — sending silence only")
            startSilenceUplink()
            return
        }
        player.play()
        audioEngine = engine
        playerNode = player
        jitter.reset()
        startSilenceUplink()
    }

    func startSilenceUplink() {
        silenceTimer?.invalidate()
        let frame = Data(count: Self.silenceFrameBytes)
        lastCapture.reset()
        let t = Timer(timeInterval: Self.silenceFrameSecs, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Real capture wins: silence only while the mic has produced nothing recently.
                if self.lastCapture.secondsSince() < Self.silenceFrameSecs * 3 { return }
                self.sendAudioPayload(frame)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        silenceTimer = t
    }

    /// 60 ms of 16 kHz mono Int16.
    nonisolated static let silenceFrameSecs: TimeInterval = 0.06
    nonisolated static let silenceFrameBytes = 16_000 * 60 / 1000 * 2

    private func sendAudioPayload(_ payload: Data) {
        guard !activePeers.isEmpty else { return }
        audioSeq &+= 1
        let frame = Self.pack(.audio, seq: audioSeq, ptsMs: 0, payload: payload)
        for r in activePeers { relaySend(frame, to: r) }
    }

    private func stopAudio() {
        silenceTimer?.invalidate(); silenceTimer = nil
        // Only a full-duplex engine has a tap; a listen-only one never instantiated its input node
        // (and touching `inputNode` here would create one — opening the very device we can't use).
        if captureConverter != nil { audioEngine?.inputNode.removeTap(onBus: 0) }
        // `AVAudioEngine.stop()` reaches `AURemoteIO::Stop`, which aborts on an audio server that
        // wedged mid-call — park it behind the call's audio closer (no-op wait when it's healthy).
        if let engine = audioEngine, let player = playerNode {
            CallManager.shared.retireCallAudio("hairpin engine", audioLive: true) {
                player.stop()
                engine.stop()
            }
        }
        audioEngine = nil; playerNode = nil
        captureConverter = nil; playbackConverter = nil
        jitter.reset()
    }

    /// Downsample a HW capture buffer to 16 kHz mono Int16 and ship 20 ms frames.
    func onCapturedAudio(_ buf: AVAudioPCMBuffer) {
        guard !activePeers.isEmpty, let conv = captureConverter else { return }
        lastCapture.mark()
        let ratio = wireFormat.sampleRate / buf.format.sampleRate
        let outCap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: outCap) else { return }
        var fed = false
        var err: NSError?
        // AVAudioPCMBuffer isn't Sendable and AVFAudio now marks this callback @Sendable, but the
        // callback is synchronous — AVAudioConverter invokes it inline, on this thread, before
        // `convert` returns — so `buf` never actually crosses a concurrency domain. Targeted here
        // rather than `@preconcurrency import AVFoundation`, which would silence every Sendable
        // diagnostic from the whole module including ones worth hearing.
        nonisolated(unsafe) let inputBuf = buf
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return inputBuf
        }
        if let err { HavenLog.call("hairpin audio convert: \(err.localizedDescription)"); return }
        guard out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let bytes = Int(out.frameLength) * 2
        sendAudioPayload(Data(bytes: ch[0], count: bytes))
    }

    private func playAudio(seq: UInt16, payload: Data) {
        guard let engine = audioEngine, let player = playerNode else { return }
        // Reorder within a small window and pace playout so brief loss/jitter doesn't glitch.
        for ordered in jitter.push(seq: seq, payload: payload) {
            let frames = AVAudioFrameCount(ordered.count / 2)
            guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: frames),
                  let dst = pcm.int16ChannelData else { continue }
            pcm.frameLength = frames
            ordered.withUnsafeBytes { raw in
                if let base = raw.bindMemory(to: Int16.self).baseAddress {
                    dst[0].update(from: base, count: Int(frames))
                }
            }
            player.scheduleBuffer(pcm, completionHandler: nil)
        }
        if !player.isPlaying { player.play() }
        _ = engine
    }

    // MARK: - Video encode (local)

    private func attachLocalVideo(_ track: RTCVideoTrack) {
        guard localRenderer == nil else { return }
        localTrack = track
        let tap = LocalFrameTap { [weak self] pixelBuffer, ptsNs in
            Task { @MainActor in self?.encodeLocal(pixelBuffer, ptsNs: ptsNs) }
        }
        track.add(tap)
        localRenderer = tap
    }

    private func detachLocalVideo() {
        if let tap = localRenderer, let track = localTrack { track.remove(tap) }
        localRenderer = nil; localTrack = nil
        if let e = encoder { VTCompressionSessionInvalidate(e); encoder = nil }
    }

    private func ensureEncoder(width: Int32, height: Int32) -> VTCompressionSession? {
        if let e = encoder { return e }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: width, height: height,
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let s = session else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // High profile, not Baseline. Baseline has no CABAC and no 8x8 transform, so at the same
        // bitrate it looks visibly softer/blockier — which is exactly how the relayed leg came
        // across on the far end while the direct leg looked sharp. Every device that can run this
        // app decodes High in hardware.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 60 as CFNumber)
        // Bitrate scaled to the frame size instead of a flat 800 kbps. 800k is fine for 480p and
        // starves 720p+, and the capture here is whatever the camera track hands us — so a big
        // frame got the same tiny budget and turned to mush. ~0.11 bits/pixel/frame at 30fps,
        // clamped so we never flood a WebSocket that is riding a tunnel.
        let pixels = Double(width) * Double(height)
        let target = min(max(pixels * 30.0 * 0.11, 600_000), 2_500_000)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(target) as CFNumber)
        // Tell rate control the real frame rate, otherwise it budgets for a default that doesn't
        // match and over-compresses the frames it does get.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
        encoder = s
        return s
    }

    func encodeLocal(_ pixelBuffer: CVPixelBuffer, ptsNs: Int64) {
        guard !activePeers.isEmpty else { return }
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer)), h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard let session = ensureEncoder(width: w, height: h) else { return }
        let pts = CMTime(value: ptsNs, timescale: 1_000_000_000)
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample else { return }
            Task { @MainActor in self?.onEncoded(sample) }
        }
    }

    /// Serialize an encoded H.264 sample to a self-contained Annex-B frame (SPS/PPS prepended on
    /// keyframes so the far decoder can start cold) and send it.
    private func onEncoded(_ sample: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sample),
              let dataBuffer = CMSampleBufferGetDataBuffer(sample) else { return }
        let isKey = !(CFArrayGetCount(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)) > 0
            && (unsafeBitCast(CFArrayGetValueAtIndex(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false), 0), to: CFDictionary.self)
                as NSDictionary)[kCMSampleAttachmentKey_NotSync] as? Bool == true)
        var out = Data()
        let startCode: [UInt8] = [0, 0, 0, 1]
        if isKey {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?; var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: startCode); out.append(ptr, count: size)
                }
            }
        }
        var lenTotal = 0; var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &lenTotal, dataPointerOut: &dataPtr) == noErr, let dataPtr else { return }
        // AVCC (4-byte length prefixes) → Annex-B start codes.
        var offset = 0
        let base = UnsafeRawPointer(dataPtr)
        while offset + 4 <= lenTotal {
            var nalLen: UInt32 = 0
            memcpy(&nalLen, base.advanced(by: offset), 4)
            nalLen = CFSwapInt32BigToHost(nalLen)
            offset += 4
            if offset + Int(nalLen) > lenTotal { break }
            out.append(contentsOf: startCode)
            out.append(Data(bytes: base.advanced(by: offset), count: Int(nalLen)))
            offset += Int(nalLen)
        }
        videoSeq &+= 1
        let frame = Self.pack(isKey ? .videoKey : .videoDelta, seq: videoSeq, ptsMs: 0, payload: out)
        for r in activePeers { relaySend(frame, to: r) }
    }

    // MARK: - Inbound

    func ingest(remote: String, frame: Data) {
        guard let (type, seq, _, payload) = Self.unpack(frame) else { return }
        lastInboundAt[remote] = Date()
        #if DEBUG
        var b = qaInboundBytes[remote] ?? (0, 0)
        if type == .audio { b.audio += payload.count } else { b.video += payload.count }
        qaInboundBytes[remote] = b
        #endif
        switch type {
        case .audio:
            playAudio(seq: seq, payload: payload)
        case .videoKey, .videoDelta:
            decodeRemote(remote: remote, annexB: payload, isKey: type == .videoKey)
        }
    }

    func decodeRemote(remote: String, annexB: Data, isKey: Bool) {
        // The far end's ONE relayed stream changes shape mid-call: camera (e.g. 640x480) → screen
        // share (576x1280) → camera. A decompression session is bound to the SPS it was created
        // from, so a keyframe declaring different dimensions gets a fresh decoder; reusing the old
        // one decoded nothing at all after the switch.
        if isKey, let existing = decoders[remote],
           let fmt = Self.formatDescription(fromAnnexBKeyframe: annexB) {
            let a = CMVideoFormatDescriptionGetDimensions(existing.fmt)
            let b = CMVideoFormatDescriptionGetDimensions(fmt)
            if a.width != b.width || a.height != b.height {
                VTDecompressionSessionInvalidate(existing.session)
                decoders[remote] = nil
            }
        }
        // A decoder needs SPS/PPS from a keyframe to initialize; ignore deltas until one arrives.
        if decoders[remote] == nil {
            guard isKey, let dec = Self.makeDecoder(fromAnnexBKeyframe: annexB, sink: { [weak self] pb, r in
                Task { @MainActor in self?.injectRemote(remote: r, pixelBuffer: pb) }
            }, remote: remote) else { return }
            decoders[remote] = dec
        }
        guard let dec = decoders[remote],
              let sample = Self.sampleFromAnnexB(annexB, fmt: dec.fmt) else { return }
        VTDecompressionSessionDecodeFrame(dec.session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], frameRefcon: nil, infoFlagsOut: nil)
    }

    private func injectRemote(remote: String, pixelBuffer: CVPixelBuffer) {
        let source: RTCVideoSource
        if let s = remoteSources[remote] { source = s } else {
            source = WebRTCCall.factory.videoSource()
            remoteSources[remote] = source
            let track = WebRTCCall.factory.videoTrack(with: source, trackId: "hairpin-\(remote.prefix(8))")
            remoteTracks[remote] = track
            CallManager.shared.adoptHairpinRemoteVideo(peer: remote, track: track)
        }
        #if DEBUG
        var st = qaDecoded[remote] ?? (0, 0, 0)
        st = (st.frames + 1, CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))
        qaDecoded[remote] = st
        #endif
        let rtc = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let frame = RTCVideoFrame(buffer: rtc, rotation: ._0, timeStampNs: Int64(Date().timeIntervalSince1970 * 1_000_000_000))
        let capturer = RTCVideoCapturer(delegate: source)
        source.capturer(capturer, didCapture: frame)
    }

    // MARK: - Wire framing

    static func pack(_ type: FrameType, seq: UInt16, ptsMs: UInt32, payload: Data) -> Data {
        var d = Data(capacity: 7 + payload.count)
        d.append(type.rawValue)
        d.append(UInt8(seq >> 8)); d.append(UInt8(seq & 0xff))
        d.append(UInt8((ptsMs >> 24) & 0xff)); d.append(UInt8((ptsMs >> 16) & 0xff))
        d.append(UInt8((ptsMs >> 8) & 0xff)); d.append(UInt8(ptsMs & 0xff))
        d.append(payload)
        return d
    }

    static func unpack(_ d: Data) -> (FrameType, UInt16, UInt32, Data)? {
        guard d.count >= 7, let type = FrameType(rawValue: d[d.startIndex]) else { return nil }
        let b = [UInt8](d)
        let seq = UInt16(b[1]) << 8 | UInt16(b[2])
        let pts = UInt32(b[3]) << 24 | UInt32(b[4]) << 16 | UInt32(b[5]) << 8 | UInt32(b[6])
        return (type, seq, pts, d.subdata(in: d.startIndex.advanced(by: 7)..<d.endIndex))
    }
}

/// Reorders audio frames within a small window and paces them out, so brief loss/jitter on the
/// WebSocket doesn't turn into stutter. Deliberately shallow (≈60 ms) — a voice call values low
/// latency over gap-free playout.
struct JitterBuffer {
    private var pending: [UInt16: Data] = [:]
    private var next: UInt16?
    private let depth = 3

    mutating func reset() { pending.removeAll(); next = nil }

    /// The sequence number that comes first among `keys` in 16-bit serial-number order (RFC 1982 style),
    /// so a window straddling the 65535 -> 0 wrap still starts at 65534, not at 0.
    private func earliest() -> UInt16? {
        pending.keys.reduce(nil as UInt16?) { best, k in
            guard let best else { return k }
            let d = best &- k
            return (d != 0 && d < 0x8000) ? k : best
        }
    }

    mutating func push(seq: UInt16, payload: Data) -> [Data] {
        // A frame behind the playhead (late, or a duplicate of one already played) can never be
        // played; keeping it would only count towards the overflow and drag the playhead backwards.
        if let n = next, n != seq, n &- seq < 0x8000 { return [] }
        pending[seq] = payload
        if next == nil, pending.count >= depth {
            next = earliest()
        }
        var out: [Data] = []
        while let n = next {
            if let p = pending.removeValue(forKey: n) {
                out.append(p)
                next = n &+ 1
            } else if pending.count > depth * 4, let first = earliest() {
                // The frame we are waiting for is lost for good (the sender drops a failed send, it
                // never retries): skip the hole instead of stalling playback and growing the buffer
                // without bound behind it.
                next = first
            } else {
                break
            }
        }
        return out
    }
}

/// A WebRTC renderer that hands each local camera frame's pixel buffer to a callback — how we
/// tap WebRTC's existing capture without running a second AVCaptureSession.
private final class LocalFrameTap: NSObject, RTCVideoRenderer {
    private let onFrame: (CVPixelBuffer, Int64) -> Void
    init(onFrame: @escaping (CVPixelBuffer, Int64) -> Void) { self.onFrame = onFrame }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let buf = frame.buffer as? RTCCVPixelBuffer else { return }
        onFrame(buf.pixelBuffer, frame.timeStampNs)
    }
}

// MARK: - Decoder helpers (Annex-B → CMSampleBuffer)

extension CallMediaBridge {
    /// Build a decompression session from a keyframe's SPS/PPS. `sink` receives decoded buffers.
    fileprivate static func makeDecoder(fromAnnexBKeyframe annexB: Data,
                            sink: @escaping (CVPixelBuffer, String) -> Void,
                            remote: String) -> Decoder? {
        guard let fmt = formatDescription(fromAnnexBKeyframe: annexB) else { return nil }
        return makeDecoder(fmt: fmt, sink: sink, remote: remote)
    }

    /// The H.264 format (SPS/PPS → dimensions, profile) a keyframe declares, or nil if it carries none.
    fileprivate static func formatDescription(fromAnnexBKeyframe annexB: Data) -> CMVideoFormatDescription? {
        let nals = splitAnnexB(annexB)
        var sps: [UInt8]?; var pps: [UInt8]?
        for n in nals {
            guard let first = n.first else { continue }
            switch first & 0x1f {
            case 7: sps = n
            case 8: pps = n
            default: break
            }
        }
        guard let sps, let pps else { return nil }
        var fmt: CMVideoFormatDescription?
        let created = sps.withUnsafeBufferPointer { spsPtr in
            pps.withUnsafeBufferPointer { ppsPtr -> OSStatus in
                let params: [UnsafePointer<UInt8>] = [spsPtr.baseAddress!, ppsPtr.baseAddress!]
                let sizes: [Int] = [sps.count, pps.count]
                return params.withUnsafeBufferPointer { pp in
                    sizes.withUnsafeBufferPointer { ss in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault, parameterSetCount: 2,
                            parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                            nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
                    }
                }
            }
        }
        guard created == noErr, let fmt else { return nil }
        return fmt
    }

    fileprivate static func makeDecoder(fmt: CMVideoFormatDescription,
                                        sink: @escaping (CVPixelBuffer, String) -> Void,
                                        remote: String) -> Decoder? {
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let box = DecodeSink(sink: sink, remote: remote)
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let imageBuffer, let refcon else { return }
                let sink = Unmanaged<DecodeSink>.fromOpaque(refcon).takeUnretainedValue()
                sink.sink(imageBuffer, sink.remote)
            },
            decompressionOutputRefCon: Unmanaged.passRetained(box).toOpaque())
        var session: VTDecompressionSession?
        let ok = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                              decoderSpecification: nil,
                                              imageBufferAttributes: attrs as CFDictionary,
                                              outputCallback: &record, decompressionSessionOut: &session)
        guard ok == noErr, let session else { return nil }
        return Decoder(session: session, fmt: fmt)
    }

    /// AnnexB frame → CMSampleBuffer for the decoder (converts start codes to AVCC lengths).
    static func sampleFromAnnexB(_ annexB: Data, fmt: CMVideoFormatDescription) -> CMSampleBuffer? {
        let nals = splitAnnexB(annexB).filter { n in
            guard let f = n.first else { return false }
            let t = f & 0x1f
            return t != 7 && t != 8   // parameter sets already in the format description
        }
        guard !nals.isEmpty else { return nil }
        var avcc = Data()
        for n in nals {
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(contentsOf: n)
        }
        var block: CMBlockBuffer?
        let bytes = [UInt8](avcc)
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        _ = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) }
        var sample: CMSampleBuffer?
        var sizes = [bytes.count]
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0,
                sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sizes,
                sampleBufferOut: &sample) == noErr, let sample else { return nil }
        return sample
    }

    static func splitAnnexB(_ data: Data) -> [[UInt8]] {
        let b = [UInt8](data)
        var nals: [[UInt8]] = []
        var i = 0
        var start: Int?
        while i + 3 < b.count {
            if b[i] == 0, b[i+1] == 0, b[i+2] == 0, b[i+3] == 1 {
                if let s = start { nals.append(Array(b[s..<i])) }
                i += 4; start = i; continue
            }
            if i + 2 < b.count, b[i] == 0, b[i+1] == 0, b[i+2] == 1 {
                if let s = start { nals.append(Array(b[s..<i])) }
                i += 3; start = i; continue
            }
            i += 1
        }
        if let s = start, s < b.count { nals.append(Array(b[s..<b.count])) }
        return nals
    }
}

/// Retained box so the C decode callback can reach the Swift sink + peer id.
private final class DecodeSink {
    let sink: (CVPixelBuffer, String) -> Void
    let remote: String
    init(sink: @escaping (CVPixelBuffer, String) -> Void, remote: String) { self.sink = sink; self.remote = remote }
}


/// A timestamp written from the audio tap's thread and read on the main actor.
private final class CaptureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var at: TimeInterval = 0
    func mark() { lock.lock(); at = ProcessInfo.processInfo.systemUptime; lock.unlock() }
    func reset() { lock.lock(); at = 0; lock.unlock() }
    func secondsSince() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - at
    }
}

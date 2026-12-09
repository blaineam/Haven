import Foundation
import CryptoKit

/// End-to-end sealing of call media that rides the relay's `/webrtc/hairpin` WebSocket.
///
/// The hairpin is the fallback when WebRTC cannot pair two peers: the relay pipes bytes between them.
/// Left as plain audio and video frames, the relay (and any proxy that terminates TLS in front of it)
/// could hear and see the call. So each frame is sealed between the two call peers:
///
///  * Each side picks 32 random bytes per call and sends them inside its SDP offer or answer. Those
///    frames are already sealed and signed per recipient (`seal_call_frame`), so the relay never
///    sees them.
///  * Key per direction = HKDF-SHA256(ikm: half of the smaller node id ‖ half of the larger,
///    salt: session id, info: `haven-hairpin-media-v1|<sender>|<receiver>`), used with AES-256-GCM.
///  * Wire frame = the 7-byte header ‖ 8-byte counter ‖ ciphertext ‖ 16-byte tag. The nonce is four
///    zero bytes then the counter; the header and counter are authenticated. A frame whose counter is
///    not above the highest accepted one is dropped (replay and reordering by an in-path relay).
///
/// A peer that offered no key half (an older build) gets no relayed media at all: never plain frames.
/// The same scheme is implemented for Android (`HairpinSeal.kt`) and desktop (`hairpin-seal.js`).
enum HairpinMediaCrypto {
    static let halfBytes = 32
    static let headerBytes = 7
    static let counterBytes = 8
    static let tagBytes = 16
    static let infoPrefix = "haven-hairpin-media-v1"

    static func randomHalf() -> Data {
        Data((0..<halfBytes).map { _ in UInt8.random(in: 0...255) })
    }

    static func validHalf(_ d: Data?) -> Data? {
        guard let d, d.count == halfBytes else { return nil }
        return d
    }

    /// The key that protects frames travelling from `sender` to `receiver`.
    static func key(sender: String, receiver: String, sessionId: String,
                    myHex: String, myHalf: Data, peerHex: String, peerHalf: Data) -> SymmetricKey {
        let mineFirst = myHex < peerHex
        let ikm = mineFirst ? myHalf + peerHalf : peerHalf + myHalf
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: Data(sessionId.utf8),
            info: Data("\(infoPrefix)|\(sender)|\(receiver)".utf8),
            outputByteCount: 32)
    }

    private static func nonce(_ counter: UInt64) -> AES.GCM.Nonce {
        var n = Data(count: 4)
        for shift in stride(from: 56, through: 0, by: -8) { n.append(UInt8((counter >> UInt64(shift)) & 0xff)) }
        return try! AES.GCM.Nonce(data: n)
    }

    private static func counterData(_ counter: UInt64) -> Data {
        Data(stride(from: 56, through: 0, by: -8).map { UInt8((counter >> UInt64($0)) & 0xff) })
    }

    /// Seals frames to one peer.
    final class Sealer {
        private let key: SymmetricKey
        private var counter: UInt64 = 0
        init(key: SymmetricKey) { self.key = key }

        /// `header` is the plain 7-byte frame header (type, seq, timestamp). Returns the wire frame.
        func seal(header: Data, payload: Data) -> Data? {
            counter &+= 1
            let ctr = HairpinMediaCrypto.counterData(counter)
            let aad = header + ctr
            guard let box = try? AES.GCM.seal(payload, using: key,
                                             nonce: HairpinMediaCrypto.nonce(counter), authenticating: aad)
            else { return nil }
            return aad + box.ciphertext + box.tag
        }
    }

    /// Opens frames from one peer, refusing any counter that does not move forward.
    final class Opener {
        private let key: SymmetricKey
        private var highest: UInt64 = 0
        init(key: SymmetricKey) { self.key = key }

        /// Returns (header, payload), or nil if the frame is short, altered, forged or replayed.
        func open(_ frame: Data) -> (header: Data, payload: Data)? {
            let f = Data(frame)   // re-base indices
            let minimum = HairpinMediaCrypto.headerBytes + HairpinMediaCrypto.counterBytes + HairpinMediaCrypto.tagBytes
            guard f.count >= minimum else { return nil }
            let header = f.prefix(HairpinMediaCrypto.headerBytes)
            let ctrData = f.subdata(in: HairpinMediaCrypto.headerBytes..<(HairpinMediaCrypto.headerBytes + HairpinMediaCrypto.counterBytes))
            let counter = ctrData.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard counter > highest else { return nil }
            let body = f.subdata(in: (HairpinMediaCrypto.headerBytes + HairpinMediaCrypto.counterBytes)..<(f.count - HairpinMediaCrypto.tagBytes))
            let tag = f.suffix(HairpinMediaCrypto.tagBytes)
            guard let box = try? AES.GCM.SealedBox(nonce: HairpinMediaCrypto.nonce(counter),
                                                   ciphertext: body, tag: tag),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: f.prefix(HairpinMediaCrypto.headerBytes + HairpinMediaCrypto.counterBytes))
            else { return nil }
            highest = counter
            return (Data(header), plain)
        }
    }

    /// Sealer and opener state per remote peer, for the whole call (not per relay socket, not per
    /// activation). The far side's counter check carries on across a relay -> direct -> relay switch
    /// and across a socket re-open, so ours must keep counting: a restart at counter 1 under the same
    /// key would reuse an AES-GCM nonce. State is replaced only when the key itself changes (the peer
    /// left and re-joined with fresh key halves), which is a new key and so a safe fresh counter.
    /// Cleared only when the call ends.
    final class KeyStore {
        private var sealers: [String: Sealer] = [:]
        private var openers: [String: Opener] = [:]
        private var identity: [String: Data] = [:]
        init() {}

        func sealer(_ remote: String) -> Sealer? { sealers[remote] }
        func opener(_ remote: String) -> Opener? { openers[remote] }

        /// Returns true if existing state was kept (same session and halves), false if it was (re)built.
        @discardableResult
        func install(remote: String, sessionId: String, me: String, myHalf: Data, peerHalf: Data) -> Bool {
            let id = Data(sessionId.utf8) + Data([0]) + myHalf + peerHalf
            if sealers[remote] != nil, openers[remote] != nil, identity[remote] == id { return true }
            sealers[remote] = Sealer(key: HairpinMediaCrypto.key(
                sender: me, receiver: remote, sessionId: sessionId, myHex: me, myHalf: myHalf, peerHex: remote, peerHalf: peerHalf))
            openers[remote] = Opener(key: HairpinMediaCrypto.key(
                sender: remote, receiver: me, sessionId: sessionId, myHex: me, myHalf: myHalf, peerHex: remote, peerHalf: peerHalf))
            identity[remote] = id
            return false
        }

        func removeAll() { sealers.removeAll(); openers.removeAll(); identity.removeAll() }

        /// Tests only.
        func qaInstallSealer(_ remote: String, key: SymmetricKey) { sealers[remote] = Sealer(key: key) }
    }
}

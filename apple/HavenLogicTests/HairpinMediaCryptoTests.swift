import XCTest
import CryptoKit

/// Call media that rides the relay's hairpin is sealed between the two peers; the relay sees only
/// ciphertext, and cannot alter, replay or re-aim a frame.
final class HairpinMediaCryptoTests: XCTestCase {
    private let a = String(repeating: "a", count: 64)
    private let b = String(repeating: "b", count: 64)
    private let sid = "session-1"
    private let halfA = Data(repeating: 1, count: 32)
    private let halfB = Data(repeating: 2, count: 32)

    private func key(from s: String, to r: String, mine: String, sid: String? = nil) -> SymmetricKey {
        let me = mine
        return HairpinMediaCrypto.key(sender: s, receiver: r, sessionId: sid ?? self.sid, myHex: me,
                                      myHalf: me == a ? halfA : halfB, peerHex: me == a ? b : a,
                                      peerHalf: me == a ? halfB : halfA)
    }
    private func header(_ type: UInt8 = 1) -> Data { Data([type, 0, 1, 0, 0, 0, 0]) }

    func testBothEndsDeriveTheSameKeyPerDirection() {
        let ab1 = key(from: a, to: b, mine: a), ab2 = key(from: a, to: b, mine: b)
        XCTAssertEqual(ab1.withUnsafeBytes { Data($0) }, ab2.withUnsafeBytes { Data($0) })
        let ba = key(from: b, to: a, mine: a)
        XCTAssertNotEqual(ab1.withUnsafeBytes { Data($0) }, ba.withUnsafeBytes { Data($0) }, "one key per direction")
    }

    func testRoundTripAndNothingReadableOnTheWire() throws {
        let sealer = HairpinMediaCrypto.Sealer(key: key(from: a, to: b, mine: a))
        let opener = HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b))
        let secret = Data("hello, this is a voice frame".utf8)
        let wire = try XCTUnwrap(sealer.seal(header: header(), payload: secret))
        XCTAssertNil(wire.range(of: secret), "the payload must not appear in the clear")
        XCTAssertEqual(wire.count, 7 + 8 + secret.count + 16)
        let out = try XCTUnwrap(opener.open(wire))
        XCTAssertEqual(out.payload, secret)
        XCTAssertEqual(out.header, header())
    }

    func testAlteredHeaderOrBodyIsRefused() throws {
        let sealer = HairpinMediaCrypto.Sealer(key: key(from: a, to: b, mine: a))
        let wire = try XCTUnwrap(sealer.seal(header: header(), payload: Data(repeating: 9, count: 40)))
        for i in [0, 3, 8, 20, wire.count - 1] {
            var bad = wire; bad[i] ^= 1
            XCTAssertNil(HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b)).open(bad), "byte \(i)")
        }
    }

    func testReplayAndReorderAreDropped() throws {
        let sealer = HairpinMediaCrypto.Sealer(key: key(from: a, to: b, mine: a))
        let opener = HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b))
        let f1 = try XCTUnwrap(sealer.seal(header: header(), payload: Data([1])))
        let f2 = try XCTUnwrap(sealer.seal(header: header(), payload: Data([2])))
        XCTAssertNotNil(opener.open(f2))
        XCTAssertNil(opener.open(f2), "a replayed frame")
        XCTAssertNil(opener.open(f1), "an older frame after a newer one")
    }

    func testWrongDirectionSessionOrPlainFrameIsRefused() throws {
        let sealer = HairpinMediaCrypto.Sealer(key: key(from: a, to: b, mine: a))
        let wire = try XCTUnwrap(sealer.seal(header: header(), payload: Data([7])))
        XCTAssertNil(HairpinMediaCrypto.Opener(key: key(from: b, to: a, mine: b)).open(wire), "reflected back")
        XCTAssertNil(HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b, sid: "other")).open(wire), "another session")
        XCTAssertNil(HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b)).open(header() + Data(count: 640)),
                     "an unsealed frame from an older build")
        XCTAssertNil(HairpinMediaCrypto.Opener(key: key(from: a, to: b, mine: b)).open(Data()))
    }

    /// The same vector is checked by the Android and desktop tests, so the three builds interoperate.
    func testKnownAnswerSharedWithAndroidAndDesktop() throws {
        let k = key(from: a, to: b, mine: a)
        XCTAssertEqual(k.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined(),
                       "648edb9223fd7dd01519b8b829653d05341195f51291940c88a36fdd38a806c4")
        let hex = "01000100000000" + "0000000000000001" + "52beaff7f8b60ca339a0f08af6a3f3088431077658"
        let wire = Data(stride(from: 0, to: hex.count, by: 2).map {
            UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)!
        })
        let out = try XCTUnwrap(HairpinMediaCrypto.Opener(key: k).open(wire))
        XCTAssertEqual(String(data: out.payload, encoding: .utf8), "voice")
    }

    func testKeyHalfValidation() {
        XCTAssertNil(HairpinMediaCrypto.validHalf(nil))
        XCTAssertNil(HairpinMediaCrypto.validHalf(Data(count: 31)))
        XCTAssertNotNil(HairpinMediaCrypto.validHalf(HairpinMediaCrypto.randomHalf()))
        XCTAssertNotEqual(HairpinMediaCrypto.randomHalf(), HairpinMediaCrypto.randomHalf())
    }
}

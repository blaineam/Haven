import XCTest

/// Dec 30, 2026, build 746 on a real iPhone: a post stood at 88%, iOS called it failed, and Haven crashed. The video's
/// sound had stopped coming while the finished parts were joined, and the reader was canceled in the middle of a read.
final class VideoJoinTests: XCTestCase {

    // MARK: ending a read

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ s: String) { lock.lock(); all.append(s); lock.unlock() }
        var said: [String] { lock.lock(); defer { lock.unlock() }; return all }
    }
    private final class Held: @unchecked Sendable { var done: (() -> Void)? }

    /// The crash itself: what is being read from is taken down only when that read is over, and nobody waits for it.
    func testNothingIsTakenDownInTheMiddleOfARead() {
        let log = Log(), inside = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), over = expectation(description: "the read is over")
        let gate = ReadGate { log.add("canceled") }
        DispatchQueue(label: "reads").async {
            let got: Int? = gate.through { log.add("reading"); inside.signal(); goOn.wait(); log.add("read"); return 7 }
            XCTAssertNil(got, "it comes too late to be of use")
            over.fulfill()
        }
        inside.wait()
        gate.close()
        XCTAssertEqual(log.said, ["reading"], "given up, and not touched")
        XCTAssertNil(gate.through { () -> Int? in log.add("another read"); return 1 }, "nothing new begins")
        goOn.signal()
        wait(for: [over], timeout: 5)
        XCTAssertEqual(log.said, ["reading", "read", "canceled"])
        gate.close()
        XCTAssertEqual(log.said.count, 3, "once")
    }

    private final class Use: @unchecked Sendable {
        private let lock = NSLock()
        private var inside = 0
        private(set) var ended = 0, overlaps = 0
        func enter() { lock.lock(); inside += 1; if ended > 0 { overlaps += 1 }; lock.unlock() }
        func leave() { lock.lock(); inside -= 1; lock.unlock() }
        func end() { lock.lock(); ended += 1; if inside > 0 { overlaps += 1 }; lock.unlock() }
    }
    /// Picture and sound are read from one reader, on two threads: it is taken down when both are through.
    func testTheLastOneThroughTakesItDown() {
        for round in 0..<300 {
            let use = Use(), gate = ReadGate { use.end() }, group = DispatchGroup()
            for _ in 0..<3 {
                DispatchQueue.global().async(group: group) {
                    while gate.through({ () -> Bool? in use.enter(); usleep(.random(in: 0...60)); use.leave(); return true }) != nil {}
                }
            }
            usleep(.random(in: 0...400))
            gate.close()
            group.wait()
            XCTAssertEqual(use.ended, 1, "round \(round)")
            XCTAssertEqual(use.overlaps, 0, "round \(round)")
        }
    }
    func testWhatEndsLaterIsWaitedForToo() {
        let log = Log(), gate = ReadGate { log.add("canceled") }, held = Held()
        XCTAssertNotNil(gate.hold { held.done = $0 })
        gate.close()
        XCTAssertEqual(log.said, [])
        held.done?()
        XCTAssertEqual(log.said, ["canceled"])
        XCTAssertNil(gate.hold { _ in log.add("begun") })
        XCTAssertEqual(log.said, ["canceled"])
    }

    // MARK: joining

    private var dir = URL(fileURLWithPath: "/")
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("join-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ name: String, _ base64: String) throws -> URL {
        let u = dir.appendingPathComponent(name)
        try XCTUnwrap(Data(base64Encoded: base64)).write(to: u)
        return u
    }
    private func parts() throws -> [URL] { [try write("p0.mp4", Self.part0), try write("p1.mp4", Self.part1)] }

    private func bytes(_ t: MP4Join.Track) throws -> [Data] {
        let d = try Data(contentsOf: t.file)
        return t.sizes.indices.map { d.subdata(in: Int(t.offsets[$0])..<(Int(t.offsets[$0]) + t.sizes[$0])) }
    }
    /// When each frame is shown, in the order they are stored.
    private func shown(_ t: MP4Join.Track) -> [Double] {
        t.sizes.indices.map { t.wait + Double(t.decode[$0] + t.shift[$0] - t.begins) / Double(t.timescale) }
    }

    func testPartsAndSoundGoTogetherWithoutLosingAnything() throws {
        let p = try parts(), voice = try write("s.mp4", Self.sound), out = dir.appendingPathComponent("whole.mp4")
        var told: [Double] = []
        XCTAssertTrue(MP4Join.join([(p[0], 0), (p[1], 1)], sound: voice, to: out, progress: { told.append($0) }))
        let a = try XCTUnwrap(MP4Join.read(p[0], "vide")), b = try XCTUnwrap(MP4Join.read(p[1], "vide")), s = try XCTUnwrap(MP4Join.read(voice, "soun"))
        let v = try XCTUnwrap(MP4Join.read(out, "vide")), w = try XCTUnwrap(MP4Join.read(out, "soun"))
        let pictures = try bytes(a) + bytes(b), sound = try bytes(s)
        XCTAssertEqual(try bytes(v), pictures, "every frame as it was")
        XCTAssertEqual(try bytes(w), sound, "and every bit of sound")
        XCTAssertEqual(v.description, a.description)
        XCTAssertEqual(w.description, s.description)
        XCTAssertEqual(w.groups, s.groups)
        XCTAssertEqual(v.sync, a.sync + b.sync)
        let expected = shown(a) + shown(b).map { $0 + 1 }
        for (x, y) in zip(shown(v), expected) { XCTAssertEqual(x, y, accuracy: 0.000_01) }
        for (i, x) in shown(v).sorted().enumerated() { XCTAssertEqual(x, Double(i) / 10, accuracy: 0.000_01, "no gap and no black frame where they meet") }
        XCTAssertTrue(zip(v.decode.dropFirst(), v.decode).allSatisfy { $0 > $1 })
        XCTAssertEqual(w.begins, s.begins, "the sound starts where it did")
        XCTAssertEqual(w.wait, s.wait, accuracy: 0.000_1)
        XCTAssertEqual(try XCTUnwrap(w.plays), try XCTUnwrap(s.plays), accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(v.plays), 2, accuracy: 0.001)
        XCTAssertEqual(told.last ?? 0, 1, accuracy: 0.000_1)
        XCTAssertEqual(told, told.sorted())
        let d = try Data(contentsOf: out)
        let index = try XCTUnwrap(d.range(of: Data("moov".utf8))).lowerBound, media = try XCTUnwrap(d.range(of: Data("mdat".utf8))).lowerBound
        XCTAssertLessThan(index, media, "it plays before it is all there")
        XCTAssertNil(d.range(of: Data("udta".utf8)), "it says nothing about where or on what it was made")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["p0.mp4", "p1.mp4", "s.mp4", "whole.mp4"])
    }
    func testAPartThatStartsBetweenTwoFramesKeepsItsPlace() throws {
        let p = try parts(), out = dir.appendingPathComponent("whole.mp4")
        // 1.013 s is no whole number of this file's ticks.
        XCTAssertTrue(MP4Join.join([(p[0], 0.007), (p[1], 1.013)], sound: nil, to: out))
        let v = try XCTUnwrap(MP4Join.read(out, "vide"))
        XCTAssertNil(MP4Join.read(out, "soun"))
        for (i, x) in shown(v).sorted().enumerated() { XCTAssertEqual(x, Double(i) / 10 + (i < 10 ? 0.007 : 0.013), accuracy: 0.000_05) }
    }
    func testWhatDoesNotGoTogetherIsSaidAndLeavesNothingBehind() throws {
        let p = try parts(), out = dir.appendingPathComponent("whole.mp4"), bad = dir.appendingPathComponent("bad.mp4")
        let whole = try Data(contentsOf: p[1])
        var other = whole
        let avcC = try XCTUnwrap(other.range(of: Data("avcC".utf8)))
        other[avcC.upperBound + 3] ^= 1      // made by another encoder
        try other.write(to: bad)
        XCTAssertEqual(MP4Join.odd([p[0], p[1], bad]), [2])
        XCTAssertEqual(MP4Join.odd([p[0], p[1]]), [])
        XCTAssertFalse(MP4Join.join([(p[0], 0), (bad, 1)], sound: nil, to: out))
        // Cut short by a full disk or a quit, wherever that falls: never a crash, never half a video.
        for n in stride(from: 0, to: whole.count - 1, by: 7) {
            try whole.prefix(n).write(to: bad)
            XCTAssertEqual(MP4Join.odd([p[0], bad]), [1], "\(n) bytes")
        }
        XCTAssertFalse(MP4Join.join([(p[0], 0), (bad, 1)], sound: nil, to: out))
        XCTAssertFalse(MP4Join.join([(p[0], 0)], sound: bad, to: out))
        XCTAssertFalse(MP4Join.join([], sound: nil, to: out))
        var steps = 0
        XCTAssertFalse(MP4Join.join([(p[0], 0), (p[1], 1)], sound: nil, to: out, stopped: { steps += 1; return steps > 2 }), "taken back meanwhile")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["bad.mp4", "p0.mp4", "p1.mp4"])
    }
    /// Any single wrong byte in the index: an answer, whatever it is, and no crash.
    func testADamagedIndexIsNoCrash() throws {
        let p = try parts(), bad = dir.appendingPathComponent("bad.mp4"), out = dir.appendingPathComponent("o.mp4")
        let whole = try Data(contentsOf: p[1]), from = try XCTUnwrap(whole.range(of: Data("moov".utf8))).lowerBound - 4
        for i in from..<whole.count {
            for v in [0x00, 0x7F, 0xFF] as [UInt8] where whole[i] != v {
                var d = whole
                d[i] = v
                try d.write(to: bad)
                _ = MP4Join.join([(p[0], 0), (bad, 1)], sound: nil, to: out)
            }
        }
    }

    // Ten frames each, a tenth of a second apart, stored out of order as every real part is; and two seconds of a tone.
    private static let part0 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAcRtZGF0AAAAjmWIhABHdvFDaYWrNbQfpaJyaFbqSMHqrQbq0S1ctCfoaZ16osl//9acyirZxftMWIqdZCBAlFmUmiq8zW\
        /7dh8xSCnhScwr/yH8xANCZjaXXLusjWkWOSWmBB8ltc2z81+aX1/8IAQXgHH6+bbAzMhJ7Bu9ybNN9tbyoENicB75Jj8a4sjZ///90fwFIYEAAAAIQZohbER/xIAAAAAPQZpCPCGTKYRHx9D5sNNB\
        AAAAEkGaY0nhDyZTAiP/1B8A3sncGAAAABRBmoRJ4Q8mUwIj/8fRJih67+rwiQAAAJRliIIAJ9C+lMWgP2c3Wtu0QY8mtbl78c49SvHgTuirctQJhwB/36Mg2jOMf/9Z6cB5EyFNZ8ct9YsnC/3DHb\
        DdHWMyIIYvgIeXF3z4Tjgff94/Z5+Vo6IJfG7wRxcoViqgt6LpZpZtgjjmTpU7RvPuM8HsP6krUB8Dmnnl8gJgN16MVBG6aNAMNARJR6dMEKxR59bBAAAACEGaIWxFf8WBAAAAEUGaQjwhkymEZ9kl\
        APFJ8naBAAAAD0GaY0nhDyZTAjP/2SXhYgAAAA1BmoRJ4Q8mUwIz/8uAAAADSG1vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAAAA+gAAAPoAAEAAAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQ\
        AAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAKXdHJhawAAAFx0a2hkAAAAAwAAAAAAAAAAAAAAAQAAAAAAAAPoAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAA\
        AAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAgAAAAIAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAAD6AAACAAAAQAAAAACD21kaWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAAKAAAACgAVcQAAAAAAC\
        1oZGxyAAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAVmlkZW9IYW5kbGVyAAAAAbptaW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAF6c3Ri\
        bAAAAL5zdHNkAAAAAAAAAAEAAACuYXZjMQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAgACAASAAAAEgAAAAAAAAAAQxMYXZjIGxpYngyNjQAAAAAAAAAAAAAAAAAAAAAAAAAABj//wAAADRhdmNDAW\
        QACv/hABdnZAAKrNlJbARAAAADAEAAAAUDxIllgAEABmjr4E0si/34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAN4AAADeAAAAAYc3R0cwAAAAAAAAABAAAACgAABAAAAAAYc3RzcwAA\
        AAAAAAACAAAAAQAAAAYAAAAYY3R0cwAAAAAAAAABAAAACgAACAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAoAAAABAAAAPHN0c3oAAAAAAAAAAAAAAAoAAACSAAAADAAAABMAAAAWAAAAGAAAAJgAAA\
        AMAAAAFQAAABMAAAARAAAAFHN0Y28AAAAAAAAAAQAAADAAAAA9dWR0YQAAADVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAAhpbHN0
        """
    private static let part1 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAcVtZGF0AAAAj2WIhABHdvFDaYWrNbQfpaJyaFbqSMHqrQbq0S1ctCfoaZ16osl//9acyirZxftMWIqdZCBAlFmUmiq8zW\
        /7dh8xSCnhScwr/yH8xANCZjaXXLusjWkWOPMJrwgy1NmgjZDapuFZP82/9W/VWF4c6zyGEfV36eRieoOKcdBT7yZNXyLLPuFb/Sqi7fbHtiTRAAAACEGaIWxEf8SAAAAAD0GaQjwhkymER9QxztXz\
        RwAAABhBmmRJ4Q8mUwU8V9U5en3MQRzSVUlqomwAAAAIAZ6DakZ/5h0AAACdZYiCACfQvpTFoD9nN1rbtEGPJrW5e/HOPUrx4E7oq3LUCYcAf9+jINozjH//WenAeRMhTWfHLfWLJwv9wx2w3R1jMi\
        CGL4CHlxd8+E44H3/eP2eflaOiCXxu8EcXKUlzPt9I4M0r80jnEwFmatZcHt0VHa+w9tSu+u8tGv0poGFDnBGal2TGFzxtyvRrIavBy3Jzb9gVe+SCMCCfgQAAAAhBmiFsRX/FgQAAAA1BmkI8IZMp\
        hGfOEaf9AAAAEEGaY0nhDyZTAjP/2SPJkAIAAAANQZqESeEPJlMCM//LgAAAA2Btb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAD6AABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAA\
        EAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACr3RyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAD6AAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAA\
        AAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAIAAAACAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAA+gAAAgAAAEAAAAAAidtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAACgAAAAoAFXEAAAAAA\
        AtaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAHSbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABknN0\
        YmwAAAC+c3RzZAAAAAAAAAABAAAArmF2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAIAAgAEgAAABIAAAAAAAAAAEMTGF2YyBsaWJ4MjY0AAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAA0YXZjQw\
        FkAAr/4QAXZ2QACqzZSWwEQAAAAwBAAAAFA8SJZYABAAZo6+BNLIv9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAADegAAA3oAAAAGHN0dHMAAAAAAAAAAQAAAAoAAAQAAAAAGHN0c3MA\
        AAAAAAAAAgAAAAEAAAAGAAAAMGN0dHMAAAAAAAAABAAAAAMAAAgAAAAAAQAADAAAAAABAAAEAAAAAAUAAAgAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAKAAAAAQAAADxzdHN6AAAAAAAAAAAAAAAKAA\
        AAkwAAAAwAAAATAAAAHAAAAAwAAAChAAAADAAAABEAAAAUAAAAEQAAABRzdGNvAAAAAAAAAAEAAAAwAAAAPXVkdGEAAAA1bWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAA\
        AAAIaWxzdA==
        """
    private static let sound = """
        AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAAAAhmcmVlAAAIe21kYXQBHFKpaaN3WftH2+JKu5aJEiRIkkG1bTtW07VtO1cZ2rjO1bTPTtinbFYdq2nauM7VxnKspyracq2mxYnHYnKspCBCBC\
        BCJKMlGVRlUpkrSmuuV1d25gbsUoEoGBgYGBjZuWWWWWWU3LLLLLLKblllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllll\
        llllllllllllllllllllllllllllllllllllllllllllllllllllll4BAJzZPRVEuhlEuxdkvn2+f/4v/P9euONauR/0/T/8P/P8eePN6l1n/T8/+n/z9dccX1WpP/T8/+n/3+utccaXSZdGKPAy6M\
        SccujFHhpmbDFc00y5lzPNNMlmjZZfkP14LsEDhKMJ1nOiqoxjUGjoojoN0DqFBug3VPRRWFK2bIt7Zs2Ed9IuEbRLi+yewjs2bIr8iRwVlzLOdiPPOc51KVGpSp555551TqnVOqeeedQnUpU888+y\
        dRvo30UUvzqXrSh2OfG12DfE7h+CnOqHm5p1Tz80/N8lTkSEHR8tihwBEvKK4uZlZzz3+f+n/261xxepcuXWq0ve+KqKA9yD/wBn0A/xmA99AP8AOhPuCHv76IQPgB33Af+DB33IP/DYT7kD/DYHuQ\
        PmzAe+gD4zBPvoMJL+HiP4xxBT+PhO/iPJ9j+HiR/j4SwYwBIMQIBEIgAEwqFg2xAJTAcBAjKH5n+n9P1z7a7/T//l//xvWt9d39fbnj6/b+f7fUeEZ14oFf+796im/e37ySm9TeUpoU379+++/fff\
        v33sFQzhLfv376AgFw1BYKhYKABEIBcJgCoSACIQAEwmFABQAIAOAPwyhCARQhBu3/jfquf0//0f/y6vjePu98nHz+v8fXD131UqAaVj0/2p6f7EovS9PpJMJOBgYGBmQNgyBgYGxYKhtC0RQEAmEw\
        sFQqEgkEohEATAFgoEgAuAJhMLBYM8AiKXAcAA/jKH5n8/2/fPlnr//D//Pd8eNJ9/nvj4/b/n/p8cV3lznXdAvw2bFVtmzpbYUiNmxs6IN2zZs2R2R2bNmzZYLBnCmzZs2UBELhsCxs2eULACQSBM\
        IhYAZwqEgkCIABMKgCQARAcA/jKH5n7/x+M/bz3+n//L//jd6cevqvGa18/4/jzL7y29KBaG/eopv3037yjfvX3lKXU379++++99++6w32uLBigKAiEwuFgsGcKABALhcMgAoFgBIEABcJhULBtiER\
        KYDgECMofmfr9v159bfb//X//PetbzNfj5518fp/n+/3p6zgndAtASV1aqw1FYD8/7HVF+P9tWrVq1atWrVq1TCoVCWrUUBALhmCwawoGcEQgEQBcAWCgUAC4AuGMLACgAQAcA/jKJw3fz/b/Hf289\
        /n//V//Pq9d/X5+szd+35/2/4/Xc751fPVUAF+f0+gQPp9Po6FgJlo+g3fQCAEO36a/proooGuiiiY2fhs2FgyxFAQCYTDIHpCQZQRAEABcAVCQUBAIgCYYwkGUKwCIpcBwA/jKH5n8/0/Xv347/T/\
        /l//xu+L53f4+2Tz9v9P6e013uUbgJ79+9Y376BJTevvKUupv37999+9v37989++6wVCnbfv30BELhcLhpCgUACIaAwBUAUCgAQCAAmFQqAJABEBwA/jKH5n+P6frz6vx4//w//z3rWcePjN86+v4/\
        5/19reKupSArXVqSV1aqwqS5atSupq6ouWrVq1Q1amrVq1TD0hYMUBQEQmGoLmrV7oDKAKAiEwmFQBlCoSBALgAFQBILRCIlhAcBAjKFSEG79/0/fnxmfp//o//nvWvHXjX7/pU19v3/b6u/nfU8a3\
        YKxFX8v5fytHWbYjx+MkzEISEhISVCQlKEhIScmFQqEvp/L+X8qBLMFwmFwsFQBQJAuAJgCoWCQUgEQBcKhYAUACADgAEAMofmf6f6/43+3t4/T//l//xvWtb8fh6318f0/5/6fVu6kKArHfvWU376\
        U3lKb96m8pTApv3797fe+/fvpj3797yhYMsRQEAwhsC4WCwUCgIBEATAG0KAiKAzAC4VAEgrAIimABwA/jKH5n+n9Pxv1W/f//B//PfF79vfr4+yefz/P9P15ZlaOQL6tWpnatWqVdRig1NWpqgi5a\
        tWrVq1atWrVq1VGr/+rUVCldWrVQKaAwBcLhUKhWApAIBAJhYASCQUCgMAAmGkKhQJABEBwAD8MonHd/P8fjf248fp//y//46nGX4++vfx19/4/x/X2l+t6c8VAA15/T6A4ee+l7zwCcXngx4BKbgn\
        6PfR555jHnnmaIbsLBm7HVokCIYgwBphcMgTBASBjCoWAFwkEgRCIAoGmFgmFohETxAOATYyk6SBSq3v/t/19ruXJJJJIkREAxG3AxG3AxG3AwPbgYHtiGI1iFDyzsuw7iGB7Yhge2IUPXAoe2IUPW\
        IUPWIUPWIUPWIUPWIUPWIUPWIUPWIUHrAFB6wBQesAUHrAFB6wBQesAUHrAHD1gCg9YAr5j7D5j7D5j7D5j7D5j7D5j7D5j7J+Z/sn5n+yfmf7J+Z/snefan5n+yd5/snefanef7J3n2jefanefane\
        Nqd59qd5+AE+MovmUVVV7+vx1d3ckkkSSJEEDsL7bsL7bsL7bsL7bsL7eeHI2A+/8DOQbzlkM7DkM7DkNnhyGzlkNnLIbOWQ2cshs5ZDZy+DZyyG9y+DZyyGzl8G9yyG9y+De5fBvcvg3uXwb3L4N7\
        j4HuXwb3HwPeb4T7n+B7j4HuPge4+E+5/hPuf4T7n+E+5/hPuf4T7nzJ0HzJ0HzJ0HzJ0HzJ0HzJ0HzJ0HzJ0HzJ0HzcAAAAMubW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAA\
        AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAn10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAB9\
        AAAAAAAAAAAAAAAAEBAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAfQAAAEAAABAAAAAAH1bWRpYQAAACBtZGhk\
        AAAAAAAAAAAAAAAAAAAfQAAAQoBVxAAAAAAALWhkbHIAAAAAAAAAAHNvdW4AAAAAAAAAAAAAAABTb3VuZEhhbmRsZXIAAAABoG1pbmYAAAAQc21oZAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAA\
        AAAAABAAAADHVybCAAAAABAAABZHN0YmwAAAB+c3RzZAAAAAAAAAABAAAAbm1wNGEAAAAAAAAAAQAAAAAAAAAAAAEAEAAAAAAfQAAAAAAANmVzZHMAAAAAA4CAgCUAAQAEgICAF0AVAAAAAAAfwwAA\
        H8MFgICABRWIVuUABoCAgAECAAAAFGJ0cnQAAAAAAAAfwwAAH8MAAAAgc3R0cwAAAAAAAAACAAAAEAAABAAAAAABAAACgAAAABxzdHNjAAAAAAAAAAEAAAABAAAAEQAAAAEAAABYc3RzegAAAAAAAA\
        AAAAAAEQAAAN4AAADhAAAAewAAAGQAAABlAAAAZgAAAGIAAABhAAAAbwAAAGMAAABmAAAAawAAAGcAAABrAAAAbgAAALUAAACvAAAAFHN0Y28AAAAAAAAAAQAAACwAAAAac2dwZAEAAAByb2xsAAAA\
        AgAAAAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAAEQAAAAEAAAA9dWR0YQAAADVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAAhpbHN0
        """
}

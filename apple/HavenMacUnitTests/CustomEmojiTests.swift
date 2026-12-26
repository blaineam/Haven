import XCTest
import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import HavenUITestHost

/// Custom emoji, GIF reactions, My GIFs and calm animation, against the real engine and the real
/// views — and the QA driver ops + `emoji` dump section the cross-device Soren step reads.
@MainActor
final class CustomEmojiTests: XCTestCase {
    // MARK: fixtures

    static func gif(frames: Int = 4, size: Int = 48, delay: Double = 0.1, seed: Int = 0) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for i in 0..<frames {
            let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: CGFloat((i * 40 + seed) % 255) / 255, green: CGFloat(seed % 200) / 255, blue: 0.7, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            // Two tones, so a drawn image never reads as a flat fill in the render checks.
            ctx.setFillColor(CGColor(red: 0.95, green: 0.2, blue: CGFloat((i * 50) % 255) / 255, alpha: 1))
            ctx.fill(CGRect(x: size / 2, y: 0, width: size / 2, height: size))
            CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// A still PNG of noise, big enough to blow the 256 KB static-emoji cap.
    static func bigPNG(side: Int = 300) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var rng = SystemRandomNumberGenerator()
        if let p = rep.bitmapData { for i in 0..<(rep.bytesPerRow * side) { p[i] = UInt8.random(in: 0...255, using: &rng) } }
        return rep.representation(using: .png, properties: [:])!
    }

    private func tag() -> String { String(UUID().uuidString.prefix(6)).lowercased() }

    // MARK: QA driver (same plumbing as FeedStoreQaDriverTests)

    private var dumpURL: URL { QaFiles.dir!.appendingPathComponent("qa-dump.json") }
    private func readDump() -> [String: Any] {
        guard let d = try? Data(contentsOf: dumpURL), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
    @discardableResult
    private func run(_ cmd: [String: Any], file: StaticString = #filePath, line: UInt = #line,
                     until expect: (([String: Any]) -> Bool)? = nil) async -> [String: Any] {
        let store = await Harness.feed()
        let before = (readDump()["dump_seq"] as? Int) ?? -1
        try! JSONSerialization.data(withJSONObject: cmd).write(to: QaFiles.dir!.appendingPathComponent("qa-cmd.json"), options: .atomic)
        XCTAssertTrue(store.handleMatrixQaURL(URL(string: "haven://qa?poke=1")!))
        await Harness.until(store, timeout: 60, "dump after \(cmd["op"] ?? "?")", file: file, line: line) {
            let d = self.readDump()
            return ((d["dump_seq"] as? Int) ?? -1) > before && (expect?(d) ?? true)
        }
        return readDump()
    }
    private func emoji(_ d: [String: Any]) -> [String: Any] { (d["emoji"] as? [String: Any]) ?? [:] }
    private func setNames(_ d: [String: Any]) -> [String] { ((emoji(d)["circle_set"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String } }
    private func lastOpError(_ d: [String: Any]) -> String? { (d["last_op"] as? [String: Any])?["error"] as? String }
    private func post(_ d: [String: Any], body: String) -> [String: Any]? {
        ((d["posts"] as? [[String: Any]]) ?? []).first { ($0["body"] as? String)?.contains(body) == true }
    }

    // MARK: the whole flow, through the QA ops

    func testEmojiOpsEndToEnd() async {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        let t = tag()
        let name = "qa-\(t)"
        let gif = Self.gif(seed: 7)

        // 1. add an animated emoji — the set converges, flagged animated, with its size.
        let added = await run(["op": "emoji_add", "name": name, "image_b64": gif.base64EncodedString()],
                              until: { self.setNames($0).contains(name) })
        let entry = ((emoji(added)["circle_set"] as? [[String: Any]]) ?? []).first { $0["name"] as? String == name }
        XCTAssertEqual(entry?["animated"] as? Bool, true)
        XCTAssertEqual(entry?["bytes"] as? Int, gif.count)
        XCTAssertNil(lastOpError(added))
        XCTAssertTrue((entry?["ref"] as? String ?? "").hasPrefix("img_"), "sealed as ordinary image media")

        // 2. a post that says :name: goes out as the token, and resolves for the reader.
        let posted = await run(["op": "post", "body": "hello :\(name): \(t)"], until: { self.post($0, body: t) != nil })
        let wire = post(posted, body: t)?["body"] as? String ?? ""
        XCTAssertTrue(wire.contains(":\(name)#"), "`:name:` was rewritten to `:name#ref8:` on send: \(wire)")
        XCTAssertGreaterThanOrEqual((emoji(posted)["inline"] as? [String: Int])?["resolved"] ?? 0, 1)
        XCTAssertEqual((emoji(posted)["inline"] as? [String: Int])?["unresolved"], 0)
        guard let id = post(posted, body: t)?["id"] as? String else { return XCTFail("post is in the dump") }

        // 3. a token reaction and a GIF reaction land as chips.
        let setEntry = CustomEmojiStore.shared.circleSet("default").first { $0.name == name }?.token
        XCTAssertNotNil(setEntry)
        let reacted = await run(["op": "react", "target_id": id, "emoji": setEntry ?? ""],
                                until: { ((self.emoji($0)["reaction_chips"] as? [String: Int])?["custom"] ?? 0) >= 1 })
        XCTAssertGreaterThanOrEqual((emoji(reacted)["reaction_chips"] as? [String: Int])?["custom"] ?? 0, 1)
        let gifReacted = await run(["op": "gif_react", "target_id": id, "image_b64": Self.gif(seed: 99).base64EncodedString()],
                                   until: { ((self.emoji($0)["reaction_chips"] as? [String: Int])?["gif"] ?? 0) >= 1 })
        XCTAssertGreaterThanOrEqual((emoji(gifReacted)["reaction_chips"] as? [String: Int])?["gif"] ?? 0, 1)
        XCTAssertEqual((emoji(gifReacted)["last_gif"] as? [String: Any])?["attached"] as? Bool, true)

        // 4. a GIF post stages like a keyboard paste: animated, within the cap, attached.
        let gp = await run(["op": "gif_post", "body": "gif \(t)", "image_b64": Self.gif(frames: 6, seed: 150).base64EncodedString()],
                           until: { self.post($0, body: "gif \(t)") != nil })
        XCTAssertEqual((emoji(gp)["last_gif"] as? [String: Any])?["animated"] as? Bool, true)
        XCTAssertEqual((emoji(gp)["last_gif"] as? [String: Any])?["attached"] as? Bool, true)
        XCTAssertEqual((post(gp, body: "gif \(t)")?["media_refs"] as? [String])?.count, 1)

        // 5. bad adds are refused with an error and change nothing.
        let before = setNames(gp)
        let badName = await run(["op": "emoji_add", "name": "Bad Name!", "image_b64": gif.base64EncodedString()],
                                until: { self.lastOpError($0) != nil })
        XCTAssertNotNil(lastOpError(badName))
        let big = await run(["op": "emoji_add", "name": "big-\(t)", "image_b64": Self.bigPNG().base64EncodedString()],
                            until: { self.lastOpError($0) != nil })
        XCTAssertNotNil(lastOpError(big), "a 300 px noise PNG is over the 256 KB static cap and is refused as it arrived")
        let dup = await run(["op": "emoji_add", "name": name, "image_b64": Self.gif(seed: 3).base64EncodedString()],
                            until: { self.lastOpError($0) != nil })
        XCTAssertNotNil(lastOpError(dup), "the name is taken")
        let garbage = await run(["op": "emoji_add", "name": "junk-\(t)", "image_b64": Data("not an image".utf8).base64EncodedString()],
                                until: { self.lastOpError($0) != nil })
        XCTAssertNotNil(lastOpError(garbage))
        XCTAssertEqual(setNames(garbage).sorted(), before.sorted(), "refused adds change nothing")

        // 6. motion.
        let tap = await run(["op": "motion", "mode": "tap"], until: { ((self.emoji($0)["motion"] as? [String: Any])?["mode"] as? String) == "tap" })
        XCTAssertEqual((emoji(tap)["motion"] as? [String: Any])?["playing"] as? Int, 0, "tap-to-play never autoplays")
        let never = await run(["op": "motion", "mode": "never"], until: { ((self.emoji($0)["motion"] as? [String: Any])?["mode"] as? String) == "never" })
        XCTAssertEqual((emoji(never)["motion"] as? [String: Any])?["playing"] as? Int, 0)
        let auto = await run(["op": "motion", "mode": "auto"], until: { ((self.emoji($0)["motion"] as? [String: Any])?["mode"] as? String) == "auto" })
        XCTAssertNotNil((emoji(auto)["motion"] as? [String: Any])?["max_playing_large"])

        // 7. remove.
        let removed = await run(["op": "emoji_remove", "name": name], until: { !self.setNames($0).contains(name) })
        XCTAssertFalse(setNames(removed).contains(name))
    }

    // MARK: most used, undrawable emoji, the Klipy card's box

    /// "Frequently used" draws a custom emoji, animated or not, as its picture in a cell the size of every other; without
    /// the picture on this device it leaves it out.
    func testFrequentlyUsedDrawsCustomEmojiAsPictures() async {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        EmojiStore.shared.wipe(); defer { EmojiStore.shared.wipe() }
        let t = tag()
        let still = Self.gif(frames: 1, seed: 31), moving = Self.gif(seed: 77)
        for (name, data) in [("st-\(t)", still), ("mv-\(t)", moving)] {
            if case .failure(let e) = await store.addCustomEmoji(circleId: "default", name: name, imageData: data, autoFit: false) { return XCTFail(e.message) }
        }
        // An add returns once the emoji is stored; the circle's set is read again from the engine just after.
        await Harness.until(store, "both emoji are in the circle's set") {
            Set(CustomEmojiStore.shared.circleSet("default").map(\.name)).isSuperset(of: ["mv-\(t)", "st-\(t)"])
        }
        let set = CustomEmojiStore.shared.circleSet("default")
        let tokens = ["mv-\(t)", "st-\(t)"].compactMap { n in set.first { $0.name == n }?.token }
        XCTAssertEqual(tokens.count, 2)
        for (i, e) in ([":gone#00000000:"] + tokens + ["🎉"]).enumerated() { for _ in 0..<(9 - i) { EmojiStore.shared.record(e) } }
        XCTAssertEqual(EmojiStore.shared.frequent(4, circleId: "default"), tokens + ["🎉", "❤️"], "the one with no picture here is left out")
        XCTAssertFalse(EmojiStore.shared.frequent(16, circleId: "some-other-circle").contains { $0.contains("#") }, "nor in a circle that does not have it")
        XCTAssertFalse(EmojiStore.shared.frequentForMenu(16).contains { $0.contains("#") }, "a menu of words offers none")
        for e in tokens + ["🎉", "❤️", "\u{1FAFD}"] {
            let host = NSHostingView(rootView: EmojiCell(glyph: e, circleId: "default"))
            XCTAssertEqual(host.fittingSize, CGSize(width: EmojiCell.side, height: EmojiCell.side), "\(e): every cell is the same size")
        }
    }

    /// Everything the picker offers is really drawn on this device: no two offered emoji can both be the missing-glyph
    /// box, and what is not assigned to anything is refused.
    func testOfferedEmojiAreAllDrawable() throws {
        for s in ["\u{1FFFE}", "\u{1FAFF}", "\u{1FAFD}", "\u{1FAFE}"] { XCTAssertFalse(EmojiDrawProbe.canDraw(s), "nothing is assigned here") }
        for s in ["😀", "❤️", "👍🏽", "👨‍👩‍👧‍👦", "🇫🇷", "1️⃣", "👩🏻‍🤝‍👩🏿"] { XCTAssertTrue(EmojiCatalog.canShow(s), s) }
        let box = try XCTUnwrap(EmojiDrawProbe.glyph("\u{1FAFD}"))
        for item in EmojiCatalog.groups.flatMap(\.items) {
            for g in [item.glyph] + item.variants {
                guard let drawn = EmojiDrawProbe.glyph(g) else { continue }   // drawn from several glyphs (a mixed couple): not the box
                XCTAssertFalse(drawn.font == box.font && drawn.id == box.id, "\(item.name) would show as a box")
            }
        }
    }

    /// The card and the GIF that replaces it share one size, inside the limits whatever the link claims.
    func testKlipyBoxSizes() {
        XCTAssertEqual(KlipyBox.size(ratio: 16.0 / 9, available: 1000), CGSize(width: 320, height: 180))
        XCTAssertEqual(KlipyBox.size(ratio: 1, available: 200), CGSize(width: 200, height: 200))
        for r in [0.01, 0.3, 1, 5.3, 400, 0, -1, .nan, .infinity] as [CGFloat] {
            for w in [nil, 0, 100, 240, 5000, .infinity] as [CGFloat?] {
                let s = KlipyBox.size(ratio: r, available: w)
                XCTAssertTrue(s.width > 0 && s.width <= KlipyBox.maxSide && s.height >= KlipyBox.minHeight && s.height <= KlipyBox.maxSide, "\(r) in \(String(describing: w)): \(s)")
            }
        }
    }

    // MARK: pieces

    func testCustomEmojiStoreRewriteResolveAndWipe() {
        let s = CustomEmojiStore.shared
        let e = EmojiSetEntry(name: "unit", ref: "img_" + String(repeating: "ab", count: 32), animated: false, width: 32, height: 32,
                              bytes: 100, author: "a", token: ":unit#abababab:")
        s.setCircle("c1", [e])
        s.setCircle("c1", [e])                                     // unchanged → no republish
        XCTAssertEqual(s.circleSet("c1"), [e])
        XCTAssertEqual(s.rewrite("x :unit: y", circleId: "c1"), "x :unit#abababab: y")
        XCTAssertEqual(s.rewrite("x :unit: y", circleId: "other"), "x :unit: y", "another circle's set is not used")
        XCTAssertNotNil(s.resolve(name: "unit", ref8: "abababab", circleId: "c1"))
        XCTAssertNotNil(s.resolve(name: "unit", ref8: "abababab", circleId: nil), "no circle context → any circle's set")
        XCTAssertNil(s.resolve(name: "unit", ref8: "00000000", circleId: "c1"))
        var relay = e; relay.packId = "pack1"
        s.setRelayEntries([relay]); s.setRelayEntries([relay])
        XCTAssertEqual(s.available(circleId: "c1").count, 1, "the circle's own name wins over a relay pack's")
        XCTAssertEqual(s.available(circleId: "c2").first?.packId, "pack1")
        XCTAssertTrue(relay.isRelay)
        s.wipe()
        XCTAssertTrue(s.circleSet("c1").isEmpty)
        XCTAssertTrue(s.available(circleId: "c2").isEmpty)
    }

    func testIngestKeepsAnimatedBytesAndEnforcesTheCap() async throws {
        let g = Self.gif(seed: 21)
        guard case .success(let r) = await AnimatedAttachment.ingest(g) else { return XCTFail("a small GIF is accepted") }
        XCTAssertTrue(r.animated)
        XCTAssertEqual(r.bytes, g.count)
        XCTAssertEqual(MediaStore.shared.rawBytes(r.ref), g, "the ORIGINAL bytes are stored — no re-encode")
        let again = await AnimatedAttachment.ingest(g)
        XCTAssertEqual(try again.get().ref, r.ref, "content-addressed: the same GIF is the same ref")

        if case .failure(let f) = await AnimatedAttachment.ingest(g, limit: 100) { XCTAssertEqual(f, .tooLarge(limit: 100)) } else { XCTFail("over the cap") }
        if case .failure(let f) = await AnimatedAttachment.ingest(Data("nope".utf8)) { XCTAssertEqual(f, .notAnImage) } else { XCTFail("garbage") }
        XCTAssertFalse(AnimatedAttachment.message(.tooLarge(limit: 16 * 1024 * 1024)).isEmpty)
        XCTAssertFalse(AnimatedAttachment.message(.notAnImage).isEmpty)

        // A still goes through the ordinary photo path and comes back as a JPEG ref.
        guard case .success(let still) = await AnimatedAttachment.ingest(Self.bigPNG(side: 64)) else { return XCTFail("a still is accepted") }
        XCTAssertFalse(still.animated)
        XCTAssertTrue(still.ref.hasPrefix("img_"))
        let animatedNow = await AnimatedRefIndex.shared.isAnimated(r.ref)
        XCTAssertTrue(animatedNow)
        let stillAnimated = await AnimatedRefIndex.shared.isAnimated(still.ref)
        XCTAssertFalse(stillAnimated)
        XCTAssertEqual(AnimatedRefIndex.shared.cached(r.ref), true)
        let notThere = await AnimatedRefIndex.shared.isAnimated("img_" + String(repeating: "0", count: 64))
        XCTAssertFalse(notThere)
    }

    func testMyGifsLibrary() async throws {
        let lib = MyGifsStore.shared
        lib.wipe()
        let g = Self.gif(seed: 33)
        let item = await lib.save(data: g)
        XCTAssertNotNil(item)
        XCTAssertEqual(lib.items.count, 1)
        let dup = await lib.save(data: g)
        XCTAssertEqual(dup?.id, item?.id, "saving the same GIF twice keeps one")
        XCTAssertEqual(lib.items.count, 1)
        let still = await lib.save(data: Self.bigPNG(side: 32))
        XCTAssertNil(still, "only animated images are kept")
        XCTAssertEqual(lib.data(for: item!), g)
        XCTAssertEqual(item?.ext, "gif")
        // From a stored media ref (the "Save to My GIFs" menu entry).
        guard case .success(let r) = await AnimatedAttachment.ingest(Self.gif(seed: 44)) else { return XCTFail() }
        let fromRef = await lib.save(mediaRef: r.ref)
        XCTAssertNotNil(fromRef)
        XCTAssertEqual(lib.items.count, 2)
        let missing = await lib.save(mediaRef: "img_" + String(repeating: "1", count: 64))
        XCTAssertNil(missing)
        lib.remove(item!)
        XCTAssertEqual(lib.items.count, 1)
        lib.wipe()
        XCTAssertTrue(lib.items.isEmpty)
    }

    func testClipboardPrefersTheAnimatedOriginal() {
        let pb = NSPasteboard.general
        pb.clearContents()
        let g = Self.gif(seed: 55)
        pb.setData(g, forType: NSPasteboard.PasteboardType("com.compuserve.gif"))
        XCTAssertTrue(Clipboard.hasImage)
        XCTAssertEqual(Clipboard.imageData(), g)
        pb.clearContents()
        XCTAssertNil(Clipboard.imageData())
    }

    func testDecodeCacheAndPlaybackBookkeeping() async throws {
        guard case .success(let r) = await AnimatedAttachment.ingest(Self.gif(frames: 5, seed: 66)) else { return XCTFail() }
        let src = AnimatedSource.media(ref: r.ref, circleId: nil)
        XCTAssertNil(AnimatedImageCache.shared.cached(src, maxPixel: 64))
        let img = await AnimatedImageCache.shared.load(src, maxPixel: 64)
        XCTAssertEqual(img?.frames.count, 5)
        XCTAssertNotNil(AnimatedImageCache.shared.cached(src, maxPixel: 64), "second look is a cache hit")
        let missing = await AnimatedImageCache.shared.load(.media(ref: "img_" + String(repeating: "2", count: 64), circleId: nil), maxPixel: 64)
        XCTAssertNil(missing, "bytes not on this device yet")
        let c = AnimationCoordinator.shared
        c.setState(id: "t1", animated: true, playing: true, large: true)
        c.setState(id: "t2", animated: true, playing: true, large: true)
        XCTAssertGreaterThanOrEqual(c.qaCounts.maxPlayingLarge, 2)
        c.setState(id: "t1", animated: true, playing: false, large: true)
        c.setState(id: "t2", animated: false, playing: false, large: true)
        c.reportLarge(id: "a", fraction: 0.9, wantsToPlay: true)
        c.reportLarge(id: "b", fraction: 0.7, wantsToPlay: true)
        XCTAssertEqual(c.largeWinner, "a")
        c.forgetLarge(id: "a")
        XCTAssertEqual(c.largeWinner, "b")
        c.forgetLarge(id: "b")
        XCTAssertNil(c.largeWinner)
        AnimatedImageCache.shared.clear()
    }

    func testEmojiImagePreparationAndDecodeHelpers() throws {
        // Static: noise PNG → ≤ 256 px / 256 KB PNG. Animated GIF: rescaled to ≤ 256 px, still animated.
        let still = try EmojiImagePrep.prepare(Self.bigPNG(side: 600)).get()
        XCTAssertFalse(still.animated)
        XCTAssertLessThanOrEqual(max(still.width, still.height), EmojiLimits.emojiMaxEdge)
        XCTAssertLessThanOrEqual(still.data.count, EmojiLimits.emojiStaticBytes)
        let anim = try EmojiImagePrep.prepare(Self.gif(frames: 5, size: 500, seed: 9)).get()
        XCTAssertTrue(anim.animated)
        XCTAssertLessThanOrEqual(max(anim.width, anim.height), EmojiLimits.emojiMaxEdge)
        let small = Self.gif(frames: 3, size: 64, seed: 2)
        XCTAssertEqual(try EmojiImagePrep.prepare(small).get().data, small, "within the caps: passed through untouched")
        if case .failure(let f) = EmojiImagePrep.prepare(Data("nope".utf8)) { XCTAssertEqual(f, .notAnImage) } else { XCTFail("not an image") }
        let decoded = try XCTUnwrap(AnimatedImageDecoder.decode(small, maxPixel: 32))
        XCTAssertEqual(decoded.frames.count, 3)
        XCTAssertEqual(AnimatedImageDecoder.frameCount(small), 3)
        XCTAssertEqual(AnimatedImageDecoder.pixelSize(small), CGSize(width: 64, height: 64))
        XCTAssertNotNil(AnimatedImageDecoder.rescaledGIF(small, maxEdge: 32))
        XCTAssertNotNil(AnimatedImageDecoder.staticEmojiPNG(Self.bigPNG(side: 400), maxEdge: 128, maxBytes: 200 * 1024))
        XCTAssertNil(AnimatedImageDecoder.staticEmojiPNG(Self.bigPNG(side: 400), maxEdge: 128, maxBytes: 10), "cannot be squeezed under 10 bytes")
        XCTAssertEqual(decoded.aspect, 1)
        XCTAssertGreaterThan(decoded.runDuration, 0)
        XCTAssertGreaterThan(decoded.cost, 0)
        XCTAssertTrue(decoded.isAnimated)
    }

    func testMotionSettingPersistsAndAnswersThePolicy() {
        let m = MotionStore.shared
        let was = m.mode
        defer { m.mode = was }
        m.mode = .never
        XCTAssertEqual(m.effective, .never)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "haven.motion.playGifs"), GifPlayMode.never.rawValue)
        m.setMode(qa: "tap"); XCTAssertEqual(m.mode, .tapToPlay); XCTAssertEqual(m.qaName, "tap")
        m.setMode(qa: "auto"); XCTAssertEqual(m.mode, .automatic); XCTAssertEqual(m.qaName, "auto")
        m.setMode(qa: "never"); XCTAssertEqual(m.qaName, "never")
        XCTAssertEqual(m.context.mode, .never)
    }

    func testRelayPacksStartEmptyAndWipeCleanly() {
        let p = RelayEmojiPacks.shared
        p.wipe()
        XCTAssertTrue(p.packs.isEmpty)
        let circleEntry = EmojiSetEntry(name: "x", ref: "img_abcd", animated: false, width: 1, height: 1, bytes: 1, author: "a", token: ":x#abcd:")
        XCTAssertNil(p.localPath(for: circleEntry), "circle entries have no relay file")
        XCTAssertNil(p.expectedPath(for: circleEntry))
        var packEntry = circleEntry; packEntry.packId = "deadbeefdeadbeef"
        XCTAssertNotNil(p.expectedPath(for: packEntry))
        XCTAssertNil(p.localPath(for: packEntry), "not downloaded")
        p.trust("deadbeefdeadbeef")
        p.refreshIfStale(force: true)            // no relay holds an HTTP token in the test host: a no-op that must not crash
        p.wipe()
    }

    // MARK: views

    /// A circle id FeedStore never refreshes, so a background `refreshEmojiSet` can't overwrite what a view test seeds.
    private let viewCircle = "emoji-view-test"

    private func seedSet() async -> EmojiSetEntry {
        guard case .success(let r) = await AnimatedAttachment.ingest(Self.gif(frames: 4, seed: 77)),
              let ref8 = EmojiToken.ref8(of: r.ref) else { fatalError("seed") }
        let e = EmojiSetEntry(name: "view", ref: r.ref, animated: true, width: 48, height: 48, bytes: r.bytes, author: "a",
                              token: ":view#\(ref8):")
        CustomEmojiStore.shared.setCircle(viewCircle, [e])
        return e
    }

    /// Render, give the off-main image decode time to land, then assert something other than a flat fill was drawn.
    private func renderSettled<V: View>(_ view: V, width: CGFloat, height: CGFloat,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        let host = await ViewBench.render(view, width: width, height: height)
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            host.layoutSubtreeIfNeeded()
            if ViewBench.colours(host) > 1 { break }
        }
        XCTAssertGreaterThan(host.fittingSize.width, 0, "the view has a size", file: file, line: line)
        XCTAssertGreaterThan(ViewBench.colours(host), 1, "something other than a flat fill was drawn", file: file, line: line)
    }

    func testViewsRenderWithCustomEmojiGifsAndSettings() async throws {
        _ = await Harness.feed()
        ViewBench.reset()
        let e = await seedSet()
        // Body text: plain, inline, jumbo, unresolved.
        await ViewBench.renderDrawn(EmojiAwareText(text: "just words", circleId: viewCircle), width: 300, height: 60)
        await ViewBench.renderDrawn(EmojiAwareText(text: "hi \(e.token) there \(e.token)", circleId: viewCircle), width: 300, height: 80)
        await ViewBench.renderDrawn(EmojiAwareText(text: "\(e.token)\(e.token)", circleId: viewCircle), width: 300, height: 120)
        await ViewBench.renderDrawn(EmojiAwareText(text: "gone :nope#00000000: here", circleId: viewCircle), width: 300, height: 60)
        // Reaction chips, all three kinds.
        await ViewBench.renderDrawn(ReactionLabel(emoji: "🔥", circleId: viewCircle), width: 120, height: 60)
        await renderSettled(ReactionLabel(emoji: e.token, circleId: viewCircle), width: 120, height: 60)
        await renderSettled(ReactionLabel(emoji: "gif:\(e.ref)", circleId: viewCircle), width: 160, height: 80)
        await ViewBench.renderDrawn(ReactionLabel(emoji: ":nope#00000000:", circleId: viewCircle), width: 160, height: 60)
        // Animated images in every role.
        let large = AnimatedImageView(source: .media(ref: e.ref, circleId: viewCircle), role: .large, maxPixel: 200).frame(width: 200, height: 200)
        await renderSettled(large, width: 220, height: 220)
        await renderSettled(CustomEmojiImage(source: .media(ref: e.ref, circleId: viewCircle), height: 24), width: 80, height: 40)
        await renderSettled(FeedMediaImage(ref: e.ref, circleId: viewCircle) { Color.gray }.frame(width: 200, height: 200), width: 220, height: 220)
        await renderSettled(AnimatedPoster(url: MediaStore.shared.storagePath(for: e.ref)!).frame(width: 100, height: 100), width: 120, height: 120)
        // The pickers and settings.
        await ViewBench.renderDrawn(ReactionPicker(circleId: viewCircle, onPick: { _ in }, onPickGif: { _ in }), width: 480, height: 700)
        await ViewBench.renderDrawn(AddEmojiSheet(circleId: viewCircle), width: 420, height: 480)
        await ViewBench.renderDrawn(MyGifsPicker { _, _ in }, width: 420, height: 480)
        await ViewBench.renderDrawn(Form { MotionSection() }.formStyle(.grouped), width: 480, height: 300)
        var text = ":vi"
        let strip = EmojiSuggestionStrip(text: Binding(get: { text }, set: { text = $0 }), circleId: viewCircle)
        await renderSettled(strip.frame(height: 50).background(Color.white), width: 320, height: 60)
        await ViewBench.renderDrawn(GifAttachMenuItems(onRef: { _ in }, showMyGifs: .constant(false)), width: 260, height: 120)
        await ViewBench.renderDrawn(SaveToMyGifsButton(ref: e.ref), width: 260, height: 60)
        await ViewBench.renderDrawn(Text("x").acceptsPastedImages { _ in }, width: 100, height: 40)
        _ = await ViewBench.render(PasteImageChip { _ in }, width: 240, height: 60)   // visible only while the pasteboard holds an image
    }

    /// Every place a custom emoji shows really plays it. Rendering "something" was not enough: chips and
    /// emoji-only messages drew their first frame and never moved, because the frame they reported was empty.
    func testAnimatedEmojiPlaysInlineAloneAndOnAReactionChip() async throws {
        _ = await Harness.feed()
        ViewBench.reset()
        try XCTSkipUnless(MotionStore.shared.effective == .autoplay, "Reduce Motion or Low Power is on: nothing plays by itself")
        let e = await seedSet()
        let views: [(String, AnyView)] = [
            ("in a sentence", AnyView(EmojiAwareText(text: "hi \(e.token) there", circleId: viewCircle))),
            ("on its own", AnyView(EmojiAwareText(text: e.token, circleId: viewCircle))),
            ("reaction chip", AnyView(ReactionLabel(emoji: e.token, circleId: viewCircle))),
            ("GIF reaction chip", AnyView(ReactionLabel(emoji: "gif:\(e.ref)", circleId: viewCircle))),
        ]
        for (name, view) in views {
            let before = AnimationCoordinator.shared.qaCounts.playing
            let host = await ViewBench.render(view, width: 200, height: 80)
            var played = false
            for _ in 0..<60 where !played {
                try? await Task.sleep(nanoseconds: 50_000_000)
                host.layoutSubtreeIfNeeded()
                played = AnimationCoordinator.shared.qaCounts.playing > before
            }
            XCTAssertTrue(played, "an animated emoji plays \(name)")
            ViewBench.reset()
        }
    }

    /// A Klipy cell is a fixed box: a very wide GIF must not spread over its neighbours and take their taps.
    func testKlipyCellKeepsItsSizeWhateverTheGif() async throws {
        let url = try XCTUnwrap(URL(string: "https://static.klipy.com/ii/qa/wide.gif"))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(NSColor.systemOrange.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 100))
        let frame = try XCTUnwrap(ctx.makeImage())
        AnimatedImageCache.shared.insertMemory(AnimatedImage(frames: [frame, frame], delays: [0.1, 0.1], sourceSize: CGSize(width: 1600, height: 100)),
                                               key: "klipy-thumb:\(url.absoluteString)", maxPixel: KlipyThumb.maxPixel)
        let host = await ViewBench.render(KlipyThumb(url: url), width: 110, height: 110)
        for _ in 0..<10 { try? await Task.sleep(nanoseconds: 30_000_000); host.layoutSubtreeIfNeeded() }
        XCTAssertGreaterThan(ViewBench.colours(host), 1, "the GIF is drawn")
        XCTAssertLessThanOrEqual(host.fittingSize.width, 110, "the cell's width is the column's, not the GIF's")
        AnimatedImageCache.shared.clear()
    }
}

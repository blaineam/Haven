import Combine
import XCTest
import SwiftUI
import AVFoundation
import ImageIO
@testable import HavenUITestHost

/// "Recover details" with real files, the real encoder and the real feed; only the photo library is made up.
@MainActor
final class RecoverDetailsTests: XCTestCase {
    private var scratch: [URL] = []
    private var refs: [String] = []

    override func tearDown() async throws {
        ViewBench.reset()
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        for r in refs { MediaStore.shared.delete(r) }
        scratch = []; refs = []
    }

    private final class Library: RecoverLibrary {
        struct Item { var url: URL; var facts: RecoverMatch.Facts; var created: Date }
        var items: [String: Item] = [:]
        var allowed = RecoverAccess.all
        var opened: [String] = [], lent: [String] = []
        /// In iCloud only.
        var cloud: Set<String> = []
        func access(asking: Bool) async -> RecoverAccess { allowed }
        func candidate(_ id: String) -> RecoverMatch.Candidate? { items[id].map { .init(id: id, facts: $0.facts, created: $0.created) } }
        func candidates(like posted: RecoverMatch.Facts, postedAt: Date) async -> [RecoverMatch.Candidate] { items.keys.sorted().compactMap(candidate) }
        func thumbnail(_ id: String) async -> CGImage? { items[id].flatMap { $0.facts.video ? nil : RecoverFrames.photo($0.url, longest: 360) } }
        func looks(_ ids: [String]) async -> [String: RecoverMatch.Look] {
            var out: [String: RecoverMatch.Look] = [:]
            for id in ids { if let cg = await thumbnail(id) { out[id] = RecoverFrames.look(cg) } }
            return out
        }
        func lend(_ id: String, edited: Bool) async -> RecoverLent {
            guard let i = items[id] else { return .gone }
            if cloud.contains(id) { return .cloud }
            lent.append(id)
            return .here(AVURLAsset(url: i.url))
        }
        func wasEdited(_ id: String) -> Bool { false }
        func file(_ id: String, edited: Bool, mayDownload: Bool, progress: @escaping @MainActor (Double) -> Void) async -> RecoverFlow.File {
            guard let i = items[id] else { return .gone }
            opened.append(id)
            let to = RecoverFrames.scratch(i.url.pathExtension)
            try? FileManager.default.copyItem(at: i.url, to: to)
            return .here(to)
        }
    }

    /// Fine texture and a bright square that wanders: enough for hard compression to spoil. `from`: seconds into the scene.
    private func clip(scene: Int, seconds: Double, bitrate: Int, from: Double = 0) async throws -> URL {
        let w = 640, h = 360, fps = 30.0
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recover-test-\(UUID().uuidString).mp4")
        scratch.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<Int(seconds * fps) {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
            let buf = try XCTUnwrap(pb)
            let t = from + Double(i) / fps
            Self.paint(buf, scene: scene, t: t)
            adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private nonisolated static func paint(_ buf: CVPixelBuffer, scene: Int, t: Double) {
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return }
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf), row = CVPixelBufferGetBytesPerRow(buf)
        let shift = Int(t * 40), cx = 320 + Int(220 * sin(t * 1.7 + Double(scene))), cy = 180 + Int(110 * cos(t * 1.1))
        for y in 0..<h {
            let p = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let big = ((x + shift) / (60 + scene * 17) + y / (45 + scene * 11)) % 2 == 0 ? 60 : 130
                let fine = ((x + shift) * 73 ^ y * 151 ^ scene * 977) % 50
                var v = big + fine
                if abs(x - cx) < 45, abs(y - cy) < 45 { v += 70 }
                let c = UInt8(min(255, v))
                p[x * 4] = c; p[x * 4 + 1] = c; p[x * 4 + 2] = c; p[x * 4 + 3] = 255
            }
        }
    }

    private func recover() -> (RecoverDetails, Library) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("recover-ledger-\(UUID().uuidString).json")
        scratch.append(file)
        let r = RecoverDetails(file: file), l = Library()
        r.library = l
        return (r, l)
    }

    /// A post of mine whose video came out far too small.
    private func post(scene: Int = 1, seconds: Double = 3, from: Double = 0) async throws -> (store: FeedStore, id: String, ref: String) {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        let small = try await clip(scene: scene, seconds: seconds, bitrate: 120_000, from: from)
        let ref = MediaStore.shared.importTrimmed(small)
        refs.append(ref)
        let posted = await store.postNow("blocky \(scene)", media: [ref])
        let id = try XCTUnwrap(posted)
        await Harness.until(store, "the post is in my feed") { store.feedItems.contains { $0.id == id } }
        return (store, id, ref)
    }

    private func finish(_ r: RecoverDetails, _ store: FeedStore, _ ref: String) async -> RecoverFlow.Result? {
        await r.start([ref], one: true)
        await Harness.until(store, timeout: 120, "it is through") { !r.running }
        if case .finished(let result) = r.steps[ref] { return result }
        return nil
    }

    func testTheOriginalIsFoundAndTheSamePostGetsTheBetterCopy() async throws {
        let (store, id, ref) = try await post()
        let before = try XCTUnwrap(store.feedItems.first { $0.id == id })
        let (r, library) = recover()
        let camera = try await clip(scene: 1, seconds: 3, bitrate: 25_000_000), other = try await clip(scene: 4, seconds: 3, bitrate: 25_000_000)
        library.items = ["other": .init(url: other, facts: .init(video: true, seconds: 3, width: 640, height: 360), created: Date()),
                         "camera": .init(url: camera, facts: .init(video: true, seconds: 3, width: 640, height: 360), created: Date().addingTimeInterval(-3600))]

        let result = await finish(r, store, ref)
        guard case .better(let from, let to) = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertGreaterThan(to, from)
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let after = try XCTUnwrap(store.feedItems.first { $0.id == id })
        refs += after.media.filter { !MediaStore.isSynthetic($0) }
        XCTAssertEqual(after.body, before.body)
        XCTAssertEqual(after.createdAt, before.createdAt, "same date, same place in the feed")
        XCTAssertEqual(MediaVariants.displayRefs(after.media).count, 1)
        XCTAssertTrue(MediaStore.shared.hasLocalFile(ref), "the copy friends have stays for now")
        await ViewBench.renderDrawn(RecoverDetailsView(post: [ref]).frame(width: 480, height: 500), height: 500)

        // Asked for once more: it is done.
        let new = try XCTUnwrap(MediaVariants.displayRefs(after.media).first)
        XCTAssertTrue(r.isRecovered(new))
    }

    func testTheBarMovesWithTheEncoderAndBothCopiesCanBeLookedAt() async throws {
        let (store, id, ref) = try await post(scene: 9, seconds: 8)
        let (r, library) = recover()
        let camera = try await clip(scene: 9, seconds: 8, bitrate: 25_000_000)
        library.items = ["camera": .init(url: camera, facts: .init(video: true, seconds: 8, width: 640, height: 360), created: Date())]
        var seen: [Double] = [], done: [Int] = []
        let watch = r.$steps.sink { steps in
            if case .compressing(let pace) = steps[ref], let f = pace.fraction, pace.pass == 1 { seen.append(f) }
        }
        let count = r.$running.dropFirst().sink { _ in done.append(r.tally.total) }
        defer { watch.cancel(); count.cancel() }
        let result = await finish(r, store, ref)
        guard case .better(let from, let to) = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertGreaterThan(seen.count, 4, "\(seen)")
        XCTAssertEqual(seen, seen.sorted(), "never backwards")
        XCTAssertGreaterThan(seen.last ?? 0, 0.9)
        XCTAssertEqual(r.tally.done, 1); XCTAssertEqual(r.tally.total, 1)
        XCTAssertEqual(r.tally.before, from); XCTAssertEqual(r.tally.after, to)
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        refs += MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media)

        // The same moment of all three was kept.
        for name in ["old", "new", "original"] { XCTAssertNotNil(r.still(name, of: ref), name) }
        let why = RecoverFlow.NoGain(old: .init(mean: 0.95, worst: 0.9), new: .init(mean: 0.955, worst: 0.91), oldBytes: from, newBytes: to,
                                     source: .init(place: .photos(id: "camera", edited: true), facts: .init(video: true, width: 640, height: 360), start: nil))
        await ViewBench.renderDrawn(RecoverCompare(ref: ref, why: why).frame(width: 480, height: 700), height: 700)
    }

    func testATrimmedPostIsMadeFromThatPartOfTheOriginal() async throws {
        let (store, id, ref) = try await post(scene: 2, seconds: 3, from: 4)
        let (r, library) = recover()
        let camera = try await clip(scene: 2, seconds: 10, bitrate: 25_000_000)
        library.items = ["camera": .init(url: camera, facts: .init(video: true, seconds: 10, width: 640, height: 360), created: Date())]
        let result = await finish(r, store, ref)
        guard case .better = result else { return XCTFail("\(String(describing: result))") }
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let new = try XCTUnwrap(MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media).first)
        refs.append(new)
        let made = await RecoverFrames.measure(try XCTUnwrap(MediaStore.shared.storagePath(for: new)), video: true)
        XCTAssertEqual(try XCTUnwrap(made).facts.seconds, 3, accuracy: 0.3, "only the part that was posted")
    }

    func testWithoutTheOriginalNothingChanges() async throws {
        let (store, id, ref) = try await post(scene: 3)
        let (r, library) = recover()
        let other = try await clip(scene: 5, seconds: 3, bitrate: 25_000_000)
        library.items = ["other": .init(url: other, facts: .init(video: true, seconds: 3, width: 640, height: 360), created: Date())]
        let gone = await finish(r, store, ref)
        XCTAssertEqual(gone, .gone)
        library.allowed = .closed
        let closed = await finish(r, store, ref)
        XCTAssertEqual(closed, .noAccess)
        XCTAssertEqual(store.feedItems.first { $0.id == id }?.media.contains(ref), true)
        XCTAssertTrue(MediaStore.shared.hasLocalFile(ref))
        await ViewBench.renderDrawn(RecoverDetailsView(post: [ref]).frame(width: 480, height: 500), height: 500)
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .contains { $0.hasPrefix(RecoverFlow.scratch) } == false, "nothing fetched is left behind")
    }

    /// No match took minutes: every longer video was read from end to end, each with a bar of its own.
    func testWithoutAnOriginalTheSearchIsSoonOverAndNotRepeated() async throws {
        let (store, id, ref) = try await post(scene: 10)
        let (r, library) = recover()
        let other = try await clip(scene: 5, seconds: 3, bitrate: 8_000_000), long = try await clip(scene: 4, seconds: 20, bitrate: 8_000_000)
        func item(_ url: URL, _ seconds: Double, _ ago: Double) -> Library.Item {
            .init(url: url, facts: .init(video: true, seconds: seconds, width: 640, height: 360), created: Date().addingTimeInterval(-ago))
        }
        library.items = ["same": item(other, 3, 60), "long 1": item(long, 20, 120), "long 2": item(long, 20, 180), "long 3": item(long, 20, 90_000),
                         "in iCloud": item(long, 20, 240)]
        library.cloud = ["in iCloud"]
        var bar: [Double] = []
        let watch = r.$steps.sink { if case .searching(let p) = $0[ref], bar.last != p { bar.append(p) } }
        defer { watch.cancel() }
        let began = Date()
        let gone = await finish(r, store, ref)
        XCTAssertEqual(gone, .gone)
        XCTAssertLessThan(Date().timeIntervalSince(began), RecoverSearch.limit + 8)
        XCTAssertEqual(bar, bar.sorted(), "one bar that never starts over")
        XCTAssertEqual(Set(library.lent).count, library.lent.count, "each is looked at once: \(library.lent)")
        XCTAssertTrue(library.lent.contains("same"))
        XCTAssertTrue(library.opened.isEmpty, "nothing is copied or downloaded for it: \(library.opened)")
        XCTAssertNotNil(r.ledger.searched?[ref])

        // With all the others: not again while the photos are the same, and again when something has come.
        library.lent = []
        func all() async {
            await r.start([ref])
            await Harness.until(store, timeout: 60, "it is through") { !r.running }
            XCTAssertEqual(r.steps[ref], .finished(.gone))
        }
        await all()
        XCTAssertEqual(library.lent, [])
        library.items["new"] = item(other, 3, 30)
        await all()
        XCTAssertTrue(library.lent.contains("new"))

        // No time at all: nothing is opened, and it says so.
        library.lent = []
        r.limit = 0
        let bailed = await finish(r, store, ref)
        XCTAssertEqual(bailed, .gone)
        XCTAssertEqual(library.lent, [])

        // The original came back: found, among all of those.
        r.limit = RecoverSearch.limit
        library.items["camera"] = item(try await clip(scene: 10, seconds: 3, bitrate: 25_000_000), 3, 300)
        let found = await finish(r, store, ref)
        guard case .better = found else { return XCTFail("\(String(describing: found))") }
        XCTAssertEqual(library.opened, ["camera"])
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        refs += MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media)
    }

    private func photo(scene: Int, width: Int, quality: CGFloat) throws -> URL {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, nil, &pb)
        let buf = try XCTUnwrap(pb)
        Self.paint(buf, scene: scene, t: 1)
        let ci = CIImage(cvPixelBuffer: buf), k = CGFloat(width) / 640
        let cg = try XCTUnwrap(CIContext().createCGImage(ci.transformed(by: .init(scaleX: k, y: k)), from: CGRect(x: 0, y: 0, width: width, height: width * 9 / 16)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recover-test-\(UUID().uuidString).jpg")
        scratch.append(url)
        try XCTUnwrap(MediaStore.encodeJPEG(cg, quality: quality)).write(to: url)
        return url
    }

    func testAPhotoIsMadeAgainFromTheLargerOne() async throws {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        let ref = MediaStore.shared.adopt(try XCTUnwrap(MediaStore.prepareImage(fileURL: try photo(scene: 1, width: 320, quality: 0.2), optimize: true)))
        refs.append(ref)
        let posted = await store.postNow("a small photo", media: [ref])
        let id = try XCTUnwrap(posted)
        await Harness.until(store, "the post is in my feed") { store.feedItems.contains { $0.id == id } }
        let (r, library) = recover()
        let old = Date().addingTimeInterval(-3600)
        library.items = ["other": .init(url: try photo(scene: 5, width: 2560, quality: 0.95), facts: .init(video: false, width: 2560, height: 1440), created: old),
                         "camera": .init(url: try photo(scene: 1, width: 2560, quality: 0.95), facts: .init(video: false, width: 2560, height: 1440), created: old)]
        let result = await finish(r, store, ref)
        guard case .better = result else { return XCTFail("\(String(describing: result))") }
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let media = try XCTUnwrap(store.feedItems.first { $0.id == id }).media
        let new = try XCTUnwrap(MediaVariants.displayRefs(media).first)
        refs.append(new)
        XCTAssertEqual(MediaVariants.displayRefs(media).count, 1)
        XCTAssertFalse(media.contains { $0.contains(ref) }, "nothing is left that names the old one")
        let made = await RecoverFrames.measure(try XCTUnwrap(MediaStore.shared.storagePath(for: new)), video: false)
        XCTAssertEqual(try XCTUnwrap(made).facts.longest, Int(MediaOptimizationTarget.imageMaxDimension))
        XCTAssertEqual(library.opened, ["camera"], "the other one isn't even opened")
    }

    /// A GIF that an earlier version posted as a still: found in the photo library, it moves again in the same post.
    func testAGifThatWasPostedAsAStillMovesAgain() async throws {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        let gif = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "photo", withExtension: "gif"))
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        let ref = MediaStore.shared.adopt(try XCTUnwrap(MediaStore.prepareImage(source: src, optimize: true)))      // as it was
        refs.append(ref)
        let posted = await store.postNow("it stood still", media: [ref])
        let id = try XCTUnwrap(posted)
        await Harness.until(store, "the post is in my feed") { store.feedItems.contains { $0.id == id } }
        let size = try XCTUnwrap(MediaStore.shared.pixelSize(ref))
        let (r, library) = recover()
        library.items = ["gif": .init(url: gif, facts: .init(video: false, width: Int(size.width), height: Int(size.height), moves: true), created: Date().addingTimeInterval(-3600))]
        let result = await finish(r, store, ref)
        guard case .better = result else { return XCTFail("\(String(describing: result))") }
        await Harness.until(store, "the post shows the one that moves") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let new = try XCTUnwrap(MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media).first)
        refs.append(new)
        let moves = await AnimatedRefIndex.shared.isAnimated(new)
        XCTAssertTrue(moves)
    }

    /// The larger file that re-optimizing replaced is still here: no photo library needed.
    func testHavensOwnLargerCopyIsUsedFirst() async throws {
        let (store, id, ref) = try await post(scene: 6)
        let large = MediaStore.shared.importTrimmed(try await clip(scene: 6, seconds: 3, bitrate: 25_000_000))
        refs.append(large)
        let (r, library) = recover()
        library.allowed = .closed
        let result = await finish(r, store, ref)
        guard case .better = result else { return XCTFail("\(String(describing: result))") }
        await Harness.until(store, "the post shows the new copy") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let new = try XCTUnwrap(MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media).first)
        refs.append(new)
        XCTAssertNotEqual(new, large)
        XCTAssertTrue(MediaStore.shared.hasLocalFile(large), "the better copy is never deleted")
        XCTAssertEqual(ReplacedMedia.all()[large], new)
    }

    /// Haven was closed after the copy was made and before the post was changed.
    func testAnInterruptedOneIsFinishedAfterOpeningHavenAgain() async throws {
        let (store, id, ref) = try await post(scene: 7)
        let made = MediaStore.shared.importTrimmed(try await clip(scene: 7, seconds: 3, bitrate: 3_000_000))
        refs.append(made)
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("recover-ledger-\(UUID().uuidString).json")
        scratch.append(list)
        var ledger = RecoverLedger()
        ledger.made[ref] = .init(ref: made, poster: nil, bytes: 2_000_000)
        try JSONEncoder().encode(ledger).write(to: list)

        let r = RecoverDetails(file: list), library = Library()
        r.library = library
        XCTAssertTrue(r.neededStems().contains(made), "no clean-up takes it")
        r.carryOn()
        await Harness.until(store, timeout: 60, "the post shows it") { store.feedItems.first { $0.id == id }?.media.contains(made) == true }
        await Harness.until(store, "it is through") { !r.running }
        XCTAssertTrue(library.opened.isEmpty, "nothing is made twice")
        let left = try JSONDecoder().decode(RecoverLedger.self, from: Data(contentsOf: list))
        XCTAssertTrue(left.made.isEmpty)
        XCTAssertEqual(left.replaced[ref], made)
    }

    /// What 744 did on a phone: the recovered copy in the post is many times larger than its length allows.
    func testAHugeRecoveredCopyIsReplacedByItselfAndNoLongerSent() async throws {
        let (store, id, small) = try await post(scene: 8)
        // A small picture can't be made this large by any encoder: an empty part at its end does it.
        let file = try await clip(scene: 8, seconds: 3, bitrate: 25_000_000)
        let end = try FileHandle(forWritingTo: file), empty = 12_000_000
        try end.seekToEnd()
        try end.write(contentsOf: withUnsafeBytes(of: UInt32(empty).bigEndian) { Data($0) } + Data("free".utf8) + Data(count: empty - 8))
        try end.close()
        let huge = MediaStore.shared.importTrimmed(file)
        refs.append(huge)
        let before = try XCTUnwrap(store.feedItems.first { $0.id == id })
        for t in await store.reoptimizeTargets() where t.media.contains(small) {
            let swapped = await store.applyReoptimized(t, media: MediaVariants.rewriteMedia(t.media, swap: [small: huge], posters: [:]))
            XCTAssertTrue(swapped)
        }
        store.refresh()
        await Harness.until(store, "the huge one is in the post") { store.feedItems.first { $0.id == id }?.media.contains(huge) == true }
        let was = await RecoverFrames.measure(try XCTUnwrap(MediaStore.shared.storagePath(for: huge)), video: true)
        let large = try XCTUnwrap(was)
        XCTAssertFalse(RecoverMatch.isWithinLimit(large.facts, bytes: large.bytes), "the test is about something: \(large.bytes)")

        let list = FileManager.default.temporaryDirectory.appendingPathComponent("recover-ledger-\(UUID().uuidString).json")
        scratch.append(list)
        var ledger = RecoverLedger()
        ledger.use(settings: RecoverDetails.settings)
        ledger.replaced = [small: huge]
        ledger.settled = [small: .recovered, huge: .recovered]
        try JSONEncoder().encode(ledger).write(to: list)
        // On its way to a second relay too.
        MediaBackupQueue.shared.enqueue(huge, circleId: "second", engine: try XCTUnwrap(store.engineForUploads), mine: true)
        let r = RecoverDetails(file: list), library = Library()
        r.library = library
        r.checkSizes(asked: true)
        await Harness.until(store, timeout: 90, "the post has another copy") { store.feedItems.first { $0.id == id }?.media.contains(huge) == false }
        await Harness.until(store, "it is through") { !r.running }

        let after = try XCTUnwrap(store.feedItems.first { $0.id == id })
        let new = try XCTUnwrap(MediaVariants.displayRefs(after.media).first)
        refs.append(new)
        XCTAssertNotEqual(new, small)
        XCTAssertEqual(after.createdAt, before.createdAt)
        XCTAssertEqual(after.body, before.body)
        let is_ = await RecoverFrames.measure(try XCTUnwrap(MediaStore.shared.storagePath(for: new)), video: true)
        let made = try XCTUnwrap(is_)
        XCTAssertTrue(RecoverMatch.isWithinLimit(made.facts, bytes: made.bytes), "\(made.bytes)")
        XCTAssertEqual(made.facts.seconds, large.facts.seconds, accuracy: 0.3)
        XCTAssertTrue(library.opened.isEmpty)
        XCTAssertEqual(r.steps[huge], .finished(.corrected(from: large.bytes, to: made.bytes)))
        await Harness.until(store, "the huge one is not sent any more") { !MediaBackupQueue.shared.hasPending(huge) }
        XCTAssertFalse(HeldPostStore.shared.items.contains { $0.needs?.contains(huge) == true }, "no friend waits for it")
        XCTAssertEqual(r.ledger.replaced[small], new)
        await ViewBench.renderDrawn(RecoverDetailsView(post: [huge]).frame(width: 480, height: 500), height: 500)
    }
}

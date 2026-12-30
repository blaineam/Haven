import XCTest
import AVFoundation
import SwiftUI
import AppKit
@testable import HavenUITestHost

/// The plans screen's comparison: that both files are what they say they are, that they run in step, and that the picture and the handle are right.
@MainActor
final class PlansVideoTests: XCTestCase {
    override func tearDown() async throws { ViewBench.reset() }

    private func track(_ name: String) async throws -> (bytes: Int, seconds: Double, size: CGSize, fps: Float, sounds: Int) {
        let url = try XCTUnwrap(PlansVideo.url(name), "\(name).mp4 is in the app"), a = AVURLAsset(url: url)
        let t = try await a.loadTracks(withMediaType: .video)
        XCTAssertEqual(t.count, 1)
        let sounds = try await a.loadTracks(withMediaType: .audio).count
        return (try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), try await a.load(.duration).seconds,
                try await t[0].load(.naturalSize), try await t[0].load(.nominalFrameRate), sounds)
    }

    /// Same clip, same picture size, same length; 30 frames against 60; no sound to interrupt music; small enough to ship.
    func testBothFilesAreTheSameClip() async throws {
        let free = try await track(PlansVideo.free), high = try await track(PlansVideo.high)
        XCTAssertEqual(free.size, high.size)
        XCTAssertEqual(free.seconds, high.seconds, accuracy: 0.001, "or the two sides drift apart at every repeat")
        XCTAssertEqual(free.fps, Float(VideoEncoderTargets.maxFrameRate(.standard)), accuracy: 0.5)
        XCTAssertEqual(high.fps, Float(VideoEncoderTargets.maxFrameRate(.high)), accuracy: 0.5)
        XCTAssertEqual(free.sounds + high.sounds, 0)
        XCTAssertLessThan(free.bytes, high.bytes)
        XCTAssertLessThan(free.bytes + high.bytes, 4_500_000)
        for f in [free, high] { XCTAssertGreaterThan(f.seconds, 3) }
    }

    /// The still shows one moment of both: the pictures are alike, and not the same.
    func testTheStillIsTheSameMoment() async throws {
        let p = PlansVideoPlayer(); await p.loadStills()
        let s = try XCTUnwrap(p.stills)
        XCTAssertEqual(s.free.width, s.high.width); XCTAssertEqual(s.free.height, s.high.height)
        func gray(_ i: CGImage) -> [UInt8] {
            var o = [UInt8](repeating: 0, count: 270 * 180)
            CGContext(data: &o, width: 270, height: 180, bitsPerComponent: 8, bytesPerRow: 270, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                .draw(i, in: CGRect(x: 0, y: 0, width: 270, height: 180))
            return o
        }
        let a = gray(s.free), b = gray(s.high), off = zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
        XCTAssertGreaterThan(off, 0.1, "two different files"); XCTAssertLessThan(off, 6, "of the same moment")
    }

    func testTheRowRepeatsWithoutAGap() async throws {
        let url = try XCTUnwrap(PlansVideo.url(PlansVideo.free)), made = await PlansVideoPlayer.endless(url, times: 5), row = try XCTUnwrap(made)
        let one = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(row.duration.seconds, one * 5, accuracy: 0.01)
        XCTAssertFalse(row.tracks[0].segments.contains(where: \.isEmpty))
        for (a, b) in zip(row.tracks[0].segments, row.tracks[0].segments.dropFirst()) {
            XCTAssertEqual(a.timeMapping.target.end.seconds, b.timeMapping.target.start.seconds, accuracy: 0.0001)
        }
    }

    func testBothSidesRunInStep() async throws {
        let p = PlansVideoPlayer(); await p.play()
        try XCTSkipUnless(p.running, "this machine can't play video")
        var most = 0.0
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            // Both clocks read at one instant.
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if let a = p.free.currentItem?.timebase, let b = p.high.currentItem?.timebase {
                let host = CMClockGetHostTimeClock()
                most = max(most, abs(CMSyncConvertTime(now, from: host, to: a).seconds - CMSyncConvertTime(now, from: host, to: b).seconds))
            }
        }
        XCTAssertGreaterThan(p.free.currentTime().seconds, 1.5)
        XCTAssertLessThan(most, 1.0 / 60, "less than one frame apart")
        p.pause(); XCTAssertEqual(p.free.rate, 0); XCTAssertEqual(p.high.rate, 0)
        let at = p.free.currentTime().seconds
        await p.play(); try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(p.free.currentTime().seconds, at, "goes on where it was"); p.pause()
    }

    func testTheHandleStaysInThePicture() {
        XCTAssertEqual(PlansVideo.split(at: 176.5, width: 353), 0.5)
        XCTAssertEqual(PlansVideo.split(at: -40, width: 353), 0.03); XCTAssertEqual(PlansVideo.split(at: 900, width: 353), 0.97)
        XCTAssertEqual(PlansVideo.split(at: 10, width: 0), 0.5); XCTAssertEqual(PlansVideo.clamped(.nan), 0.5)
    }

    func testWhenItIsAStillPicture() {
        func plays(_ reduce: Bool = false, _ still: Bool = false, _ low: Bool = false, _ heat: ProcessInfo.ThermalState = .nominal, _ gb: UInt64 = 6) -> Bool {
            PlansVideo.plays(reduceMotion: reduce, still: still, lowPower: low, thermal: heat, memory: gb * 1_000_000_000)
        }
        XCTAssertTrue(plays()); XCTAssertTrue(plays(false, false, false, .fair))
        XCTAssertFalse(plays(true)); XCTAssertFalse(plays(false, true)); XCTAssertFalse(plays(false, false, true))
        XCTAssertFalse(plays(false, false, false, .serious)); XCTAssertFalse(plays(false, false, false, .critical)); XCTAssertFalse(plays(false, false, false, .nominal, 2))
    }

    /// Free on the left of the handle, high quality on the right of it.
    func testTheCutFollowsTheHandle() async throws {
        let p = PlansVideoPlayer(); await p.loadStills()
        let l = PlansVideoLayers(p); l.lay(CGSize(width: 400, height: 250), split: 0.25, stills: p.stills)
        XCTAssertEqual(l.cut.frame, CGRect(x: 0, y: 0, width: 100, height: 250))
        for x in [l.high, l.free, l.highStill, l.freeStill] as [CALayer] { XCTAssertEqual(x.frame, CGRect(x: 0, y: 0, width: 400, height: 250)) }
        XCTAssertTrue(l.free.superlayer === l.cut); XCTAssertTrue(l.freeStill.superlayer === l.cut); XCTAssertTrue(l.high.superlayer === l.root)
        XCTAssertTrue(l.free.player === p.free); XCTAssertTrue(l.high.player === p.high)
        XCTAssertNotNil(l.freeStill.contents); XCTAssertNotNil(l.highStill.contents)
    }

    func testItDrawsOnThePlansScreen() async {
        await ViewBench.renderDrawn(VideoQualityCompare().environment(\.suiteShowcaseStill, true), width: 353, height: 250)
        await ViewBench.renderDrawn(VideoQualityCompare().environment(\.suiteShowcaseStill, true), width: 800, height: 250)
    }
}

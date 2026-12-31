import XCTest

/// TEMPORARY, never merged: pictures of a playing tall video, for a person to look at.
final class VideoFillShotTests: HavenUITestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func shoot(_ kind: String) throws {
        let app = launch(env: ["HAVEN_QA_FILL": kind, "HAVEN_QA_FILL_ROOT": root.path])
        XCTAssertTrue(text(app, containing: "fill check \(kind)").waitForExistence(timeout: 90), "the post shows")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        let out = root.appendingPathComponent("fill-shots")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var at = 0
        for wait in [1, 3, 4, 7] {
            sleep(UInt32(wait))
            at += wait
            try app.screenshot().pngRepresentation.write(to: out.appendingPathComponent("\(kind)-\(at)s.png"))
        }
    }

    func testTallVideoAlone() throws { try shoot("alone") }
    func testTallVideoInASet() throws { try shoot("set") }
}

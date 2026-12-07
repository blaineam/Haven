import XCTest

final class MediaRefTests: XCTestCase {
    func testWellFormedRefsPass() {
        let hex = String(repeating: "ab", count: 32)
        for ref in ["img_\(hex)", "vid_\(hex)", "aud_\(hex)", "file_\(hex)", "i:x", "v:abc-DEF_1", "a:9",
                    "img_6F9619FF-8B86-D011-B42D-00CF4FC964FF", "img_" + String(repeating: "z", count: 128), hex] {
            XCTAssertTrue(MediaRef.isSafe(ref), ref)
        }
    }

    func testMalformedRefsFail() {
        for ref in ["", "img_", "img_../../etc", "img_a/b", "img_a.b", "img_a b", "img_a\u{0}", "jpg_abc",
                    "../img_abc", "gif:abc", "geo:1,2", "img_é", "img_" + String(repeating: "z", count: 129),
                    "IMG_abc", "file_..", "i:", "x:abc", String(repeating: "AB", count: 32), String(repeating: "a", count: 63)] {
            XCTAssertFalse(MediaRef.isSafe(ref), ref)
        }
    }

    func testContainedStaysInsideTheDirectory() {
        let dir = URL(fileURLWithPath: "/tmp/haven-media", isDirectory: true)
        XCTAssertEqual(MediaRef.contained(in: dir, "img_abc.jpg")?.path, "/tmp/haven-media/img_abc.jpg")
        XCTAssertNil(MediaRef.contained(in: dir, "../x.jpg"))
        XCTAssertNil(MediaRef.contained(in: dir, "a/b.jpg"))
        XCTAssertNil(MediaRef.contained(in: dir, ".."))
        XCTAssertNil(MediaRef.contained(in: dir, ""))
    }

    func testDeclaredBodyLimit() {
        XCTAssertTrue(BodyLimit.acceptsDeclared(-1, limit: 10))      // undeclared → streaming cap decides
        XCTAssertTrue(BodyLimit.acceptsDeclared(10, limit: 10))
        XCTAssertFalse(BodyLimit.acceptsDeclared(11, limit: 10))
        XCTAssertFalse(BodyLimit.acceptsDeclared(Int64.max, limit: 10))
    }
}

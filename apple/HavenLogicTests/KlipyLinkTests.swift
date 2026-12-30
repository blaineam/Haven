import XCTest
@testable import HavenLogicTests

/// Klipy GIF link rules and the search-response parser. docs/klipy-gifs.json is the cross-platform contract.
final class KlipyLinkTests: XCTestCase {
    private func spec() throws -> [String: Any] {
        // From the test bundle (the QA VM has no checkout), else from the repo next to this file.
        let url = Bundle(for: Self.self).url(forResource: "klipy-gifs", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("docs/klipy-gifs.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testConstantsMatchSpec() throws {
        let s = try spec()
        XCTAssertEqual(KlipyLink.hosts, Set(try XCTUnwrap(s["mediaHosts"] as? [String])))
        XCTAssertEqual(KlipyLink.extensions, Set(try XCTUnwrap(s["mediaExtensions"] as? [String])))
        XCTAssertEqual(KlipyLink.maxLength, s["maxUrlLength"] as? Int)
        let r = try XCTUnwrap(s["dimensionRange"] as? [Int])
        XCTAssertEqual(KlipyLink.dimensionRange, r[0]...r[1])
        let api = try XCTUnwrap(s["api"] as? [String: Any])
        XCTAssertEqual(api["sendCustomerId"] as? Bool, false)
        XCTAssertEqual(api["cacheMedia"] as? Bool, false)
        XCTAssertEqual(api["shareTrigger"] as? Bool, false)
    }

    func testValidLinks() throws {
        let a = try XCTUnwrap(KlipyLink.parse("https://static.klipy.com/ii/abc/def/x_1-2.gif#w=498&h=280"))
        XCTAssertEqual(a.url.absoluteString, "https://static.klipy.com/ii/abc/def/x_1-2.gif")
        XCTAssertEqual(a.width, 498); XCTAssertEqual(a.height, 280)
        XCTAssertNotNil(KlipyLink.parse("  https://static1.klipy.com/a/b.webp\n"))
        XCTAssertNil(try XCTUnwrap(KlipyLink.parse("https://static2.klipy.com/a.GIF")).width)
    }

    func testRefusesAnythingElse() {
        let bad = [
            "http://static.klipy.com/a.gif", "https://klipy.com/a.gif", "https://api.klipy.com/a.gif",
            "https://static.klipy.com.evil.com/a.gif", "https://evil.com/static.klipy.com/a.gif",
            "https://evil.com@static.klipy.com/a.gif", "https://static.klipy.com@evil.com/a.gif",
            "https://static.klipy.com:8443/a.gif", "https://STATIC.klipy.com/a.gif", "https://static.klipy.com/a.gif?x=1",
            "https://static.klipy.com/../a.gif", "https://static.klipy.com/a b.gif", "https://static.klipy.com/a.png",
            "https://static.klipy.com/a.gif#w=0&h=10", "https://static.klipy.com/a.gif#w=5000&h=10", "https://static.klipy.com/a.gif#x=1",
            "https://static.klipy.com/a.gif#w=1&h=2&z=3", "https://static.klipy.com/a.gif #w=1&h=2", "look https://static.klipy.com/a.gif",
            "https://static.klipy.com/a.gif and more", "https://static.klipy.com", "https://static.klipy.com/", "https://static.klipy.com/\u{0430}.gif",
            "https://static.klipy.com/a.gif\\b", "javascript:alert(1)", "", "   ",
            "https://static.klipy.com/" + String(repeating: "a", count: 600) + ".gif",
        ]
        for s in bad { XCTAssertNil(KlipyLink.parse(s), "must refuse: \(s)") }
    }

    func testPickBecomesALinkOrNothing() {
        XCTAssertEqual(KlipyLink.message(url: "https://static.klipy.com/a.gif", width: 10, height: 5), "https://static.klipy.com/a.gif#w=10&h=5")
        XCTAssertEqual(KlipyLink.message(url: "https://static.klipy.com/a.gif", width: nil, height: nil), "https://static.klipy.com/a.gif")
        XCTAssertNil(KlipyLink.message(url: "https://evil.com/a.gif", width: 10, height: 5))
    }

    func testParsesTheDocumentedResponse() throws {
        let json = """
        {"result":true,"data":{"data":[
          {"id":9007199254740993123,"slug":"cat-wave","title":"Cat","type":"gif","tags":[],"blur_preview":"data:image/jpeg;base64,AAAA",
           "file":{"md":{"gif":{"url":"https://static.klipy.com/ii/a/md.gif","width":498,"height":280,"size":1},"webp":{"url":"https://static.klipy.com/ii/a/md.webp","width":498,"height":280,"size":1}},
                   "xs":{"gif":{"url":"https://static1.klipy.com/ii/a/xs.gif","width":90,"height":50,"size":1}}}},
          {"id":2,"slug":"evil","title":"x","type":"gif","file":{"md":{"gif":{"url":"https://evil.com/a.gif","width":1,"height":1}}}},
          {"id":3,"slug":"fallback","file":{"md":{"gif":{"url":"http://static.klipy.com/a.gif"},"webp":{"url":"https://static2.klipy.com/b.webp","width":10,"height":20}}}}
        ],"current_page":1,"per_page":24,"has_next":true}}
        """
        let p = try XCTUnwrap(KlipyResponse.parse(Data(json.utf8)))
        XCTAssertTrue(p.hasNext)
        XCTAssertEqual(p.items.map(\.id), ["cat-wave", "fallback"], "an off-allowlist item is dropped")
        XCTAssertEqual(p.items[0].sources.map(\.url.absoluteString), ["https://static.klipy.com/ii/a/md.gif", "https://static.klipy.com/ii/a/md.webp"], "best first")
        XCTAssertEqual(p.items[0].sources[0].width, 498)
        XCTAssertEqual(p.items[0].thumb.absoluteString, "https://static1.klipy.com/ii/a/xs.gif")
        XCTAssertEqual(p.items[1].sources.map(\.url.absoluteString), ["https://static2.klipy.com/b.webp"], "http gif is refused, the https webp is used")
        XCTAssertNil(KlipyResponse.parse(Data("{\"result\":false}".utf8)))
        XCTAssertNil(KlipyResponse.parse(Data("nope".utf8)))
    }

    /// A pick is attached as the GIF itself: the best size that loads and fits, each asked for once; if none does it is an
    /// error, never a link.
    func testAPickIsTheFirstFileThatLoadsAndFits() async throws {
        let item = KlipyItem(id: "x", title: "", thumb: URL(string: "https://static.klipy.com/t.gif")!,
                             sources: ["big", "gone", "ok", "later"].compactMap { KlipyLink.parse("https://static.klipy.com/\($0).gif") })
        var asked: [String] = []
        func pick(_ fits: Set<String>) async throws -> String {
            asked = []
            return try await item.attached(load: { s in
                asked.append(s.url.lastPathComponent)
                if s.url.lastPathComponent == "gone.gif" { throw URLError(.fileDoesNotExist) }
                return Data(s.url.lastPathComponent.utf8)
            }, attach: { d in
                let name = String(decoding: d, as: UTF8.self)
                return fits.contains(name) ? .success("img_" + name) : .failure(.tooLarge)
            })
        }
        let ref = try await pick(["ok.gif", "later.gif"])
        XCTAssertEqual(ref, "img_ok.gif")
        XCTAssertEqual(asked, ["big.gif", "gone.gif", "ok.gif"], "the next size only when one does not do, and nothing after it")
        do { _ = try await pick([]); XCTFail("nothing fits") } catch { XCTAssertEqual(error as? KlipyItem.AttachFailure, .tooLarge) }
        do { _ = try await item.attached(load: { _ in throw URLError(.timedOut) }, attach: { _ in .success("") }); XCTFail("nothing loads") }
        catch { XCTAssertEqual(error as? KlipyItem.AttachFailure, .notLoaded) }
    }
}

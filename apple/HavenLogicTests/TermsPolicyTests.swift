import XCTest

final class TermsPolicyTests: XCTestCase {
    func testVersionTwoIsCurrent() {
        // the terms page says "Version 2"; desktop and Android carry the same number.
        XCTAssertEqual(TermsPolicy.currentVersion, 2)
    }

    func testNeverAgreedIsNotAccepted() {
        XCTAssertFalse(TermsPolicy.isAccepted(storedVersion: 0))
    }

    func testVersionOneHoldersAreAskedAgain() {
        XCTAssertFalse(TermsPolicy.isAccepted(storedVersion: 1))
    }

    func testCurrentOrNewerIsAccepted() {
        XCTAssertTrue(TermsPolicy.isAccepted(storedVersion: 2))
        XCTAssertTrue(TermsPolicy.isAccepted(storedVersion: 3), "a newer record (downgrade) never re-prompts")
    }

    func testBumpingTheVersionRePrompts() {
        XCTAssertTrue(TermsPolicy.isAccepted(storedVersion: 2, current: 2))
        XCTAssertFalse(TermsPolicy.isAccepted(storedVersion: 2, current: 3))
    }

    func testLinksAreHttps() {
        XCTAssertEqual(TermsPolicy.fullTermsURL.scheme, "https")
        XCTAssertEqual(TermsPolicy.privacyPolicyURL.absoluteString, "https://wemiller.com/privacy/#haven")
    }
}

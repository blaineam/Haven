import XCTest
import LocalAuthentication

final class CircleLockPolicyTests: XCTestCase {
    func testOnlyAMissingPasscodeOpensWithoutAuthentication() {
        XCTAssertTrue(CircleLockPolicy.opensWithoutAuthentication(canEvaluateErrorCode: LAError.Code.passcodeNotSet.rawValue))
        let keepLocked: [LAError.Code] = [.biometryLockout, .biometryNotAvailable, .biometryNotEnrolled,
                                          .notInteractive, .systemCancel, .userCancel, .authenticationFailed]
        for code in keepLocked {
            XCTAssertFalse(CircleLockPolicy.opensWithoutAuthentication(canEvaluateErrorCode: code.rawValue), "\(code)")
        }
        XCTAssertFalse(CircleLockPolicy.opensWithoutAuthentication(canEvaluateErrorCode: nil))
        XCTAssertFalse(CircleLockPolicy.opensWithoutAuthentication(canEvaluateErrorCode: -9999))
    }

    func testTurningTheLockOffNeedsAuthentication() {
        XCTAssertEqual(CircleLockPolicy.change(currentlyRequired: true, to: false), .requiresAuthentication)
        XCTAssertEqual(CircleLockPolicy.change(currentlyRequired: false, to: true), .apply)
        XCTAssertEqual(CircleLockPolicy.change(currentlyRequired: true, to: true), .none)
        XCTAssertEqual(CircleLockPolicy.change(currentlyRequired: false, to: false), .none)
    }

    func testManagementHiddenWhileLocked() {
        XCTAssertFalse(CircleLockPolicy.managementVisible(isLocked: true))
        XCTAssertTrue(CircleLockPolicy.managementVisible(isLocked: false))
    }

    func testManagingALockedCircleAsksForTheOwnerAgainEvenWhileItIsOpen() {
        for action in CircleLockPolicy.ManagementAction.allCases {
            XCTAssertEqual(CircleLockPolicy.needsOwner(action, lockRequired: true), action != .block, "\(action)")
            XCTAssertFalse(CircleLockPolicy.needsOwner(action, lockRequired: false), "\(action)")
        }
    }
}

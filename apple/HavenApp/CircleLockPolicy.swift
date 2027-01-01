import Foundation
import LocalAuthentication

/// The rules behind the per-circle Face ID / Touch ID lock, kept free of SwiftUI and the
/// engine so they can be unit tested. `BiometricGate` and `CircleSettingsView` apply them.
enum CircleLockPolicy {
    /// `canEvaluatePolicy(.deviceOwnerAuthentication)` failed with `code` (an `LAError.Code`
    /// raw value, or nil when no error object came back). Should the circle open anyway?
    ///
    /// Only when the device has no passcode at all: then there is no owner check that could
    /// ever pass, and refusing would trap the person out of their own circle. Every other
    /// failure (biometry lockout, an unavailable authentication service, an unknown error)
    /// keeps the circle locked: a failure to ask is not an answer.
    static func opensWithoutAuthentication(canEvaluateErrorCode code: Int?) -> Bool {
        code == LAError.Code.passcodeNotSet.rawValue
    }

    /// What it takes to apply a change to a circle's lock setting.
    enum Change: Equatable {
        /// Nothing changes.
        case none
        /// Apply at once (turning the lock ON never needs the owner's say-so).
        case apply
        /// Only after the device owner authenticates (turning the lock OFF).
        case requiresAuthentication
    }

    static func change(currentlyRequired: Bool, to newValue: Bool) -> Change {
        if currentlyRequired == newValue { return .none }
        return newValue ? .apply : .requiresAuthentication
    }

    /// Whether the circle's management screens (members, invite, settings, relays, rename,
    /// leave) may be shown. A locked circle shows its lock screen instead.
    static func managementVisible(isLocked: Bool) -> Bool { !isLocked }

    /// What the management screens of an opened circle can change for everyone in it, or for good.
    enum ManagementAction: CaseIterable {
        case rename, leave, changeRelays, removeMember
        /// Getting away from someone never waits for a prompt.
        case block
    }

    /// Does this need the device owner again, on a circle that has a lock? That it is open says who opened
    /// it, not who is holding the device now.
    static func needsOwner(_ action: ManagementAction, lockRequired: Bool) -> Bool {
        lockRequired && action != .block
    }
}

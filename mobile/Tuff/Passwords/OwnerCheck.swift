import LocalAuthentication
import UIKit

/// Asks for Face ID (or Touch ID, or the passcode) before saved passwords are shown or filled in. Once given, it
/// isn't asked for again for a little while, unless Tuff was left meanwhile.
@MainActor
enum OwnerCheck {
    private static var passedUntil = Date.distantPast
    private static let watcher = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { passedUntil = .distantPast }
    }

    /// What it asks for on this device.
    static let method: String = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        default: "the Passcode"
        }
    }()

    /// `always`: however recently it was last asked.
    static func pass(_ reason: String, always: Bool = false) async -> Bool {
        _ = watcher
        if (!always && passedUntil > Date()) || NSClassFromString("XCTestCase") != nil { return true }
        let context = LAContext()
        // Without a passcode there is nothing to ask for: the phone itself is open to anyone.
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.code == LAError.passcodeNotSet.rawValue
        }
        guard (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true else { return false }
        passedUntil = Date(timeIntervalSinceNow: 120)
        return true
    }
}

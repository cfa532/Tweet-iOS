import UIKit

/// `isIdleTimerDisabled` is one app-wide switch, but fullscreen media and uploads
/// each need the screen kept on, possibly at the same time. Each names its reason
/// here, and the screen may sleep only once no reason remains, so one feature
/// finishing cannot release another feature's hold.
@MainActor
enum KeepAwake {
    enum Reason {
        case fullscreenMedia
        case upload
    }

    private static var reasons = Set<Reason>()

    static func set(_ reason: Reason, _ active: Bool) {
        if active {
            reasons.insert(reason)
        } else {
            reasons.remove(reason)
        }
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }
}

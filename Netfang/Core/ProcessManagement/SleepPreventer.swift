import Foundation

/// Prevents idle system sleep while a long-running measurement is active.
///
/// Uses `ProcessInfo.beginActivity(options:reason:)`. Note that closing the lid of a MacBook
/// without an external display still puts the Mac to sleep – macOS does not allow apps to
/// prevent that.
@MainActor
final class SleepPreventer {
    private var activity: NSObjectProtocol?

    var isActive: Bool { activity != nil }

    func begin(reason: String) {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: reason
        )
    }

    func end() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
    }
}

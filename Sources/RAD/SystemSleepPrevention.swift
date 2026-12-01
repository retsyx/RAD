import Foundation

/// Keeps the Mac out of idle system sleep, and therefore standby, while
/// active. The display may still sleep. A closed lid, an explicit Sleep
/// command and a critically low battery still put the Mac to sleep.
final class SystemSleepPrevention {
    private let reason: String
    private var activity: NSObjectProtocol?

    init(reason: String) { self.reason = reason }

    deinit { if let activity { ProcessInfo.processInfo.endActivity(activity) } }

    var isActive: Bool {
        get { activity != nil }
        set {
            if newValue, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: reason)
            } else if !newValue, let activity {
                self.activity = nil
                ProcessInfo.processInfo.endActivity(activity)
            }
        }
    }
}

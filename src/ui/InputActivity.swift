import Foundation

// This session belongs to the app, not to the visibility of its menu or panel.
// Keep a single request across refreshes and allow the Mac to sleep when idle.
@MainActor
final class InputActivity {
    private(set) var token: NSObjectProtocol?

    func update(ready: Bool, inputEnabled: Bool) {
        guard ready && inputEnabled else {
            stop()
            return
        }
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Skypro interactive pointer input"
        )
    }

    func stop() {
        guard let active = token else { return }
        token = nil
        ProcessInfo.processInfo.endActivity(active)
    }
}

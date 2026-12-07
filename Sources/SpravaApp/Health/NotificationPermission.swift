import Foundation
import UserNotifications

/// Reads and requests notification permission from the app process, the identity shown in System Settings.
/// The background runtime reports its own check in the heartbeat.
enum NotificationPermission {
    static func current() async -> Bool? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .denied: return false
        default: return nil
        }
    }

    static func ask() {
        // A `swift build` binary or a test run has no bundle identity, and UNUserNotificationCenter needs one.
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

import Foundation
import FoundationModels
import Services
import UserNotifications

/// Notifications under the app's identity. A helper inside the bundle has the app's bundle as its main bundle;
/// whether macOS delivers its notifications is spike h (architecture 3.7). Outside a bundle (a `swift build`
/// binary) there is no identity, and posting is skipped and reported.
enum Notifier {
    static var hasBundle: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    static func authorized() -> Bool? { authorization().allowed }

    static func authorization(timeout: TimeInterval = 5) -> AlertsJob.Authorization {
        guard hasBundle else { return .noBundle }
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: AlertsJob.Authorization = .unknownStatus
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional: result = .allowed
            case .denied: result = .denied
            case .notDetermined: result = .notDetermined
            default: break
            }
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success ? result : .timedOut
    }

    static func post(title: String, body: String, id: String) -> Bool {
        guard hasBundle else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        UNUserNotificationCenter.current().add(request) { error in
            ok = error == nil
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + 5) == .success && ok
    }
}

/// The clerk's line on the Health page: whether the on-device model is available, and its context size.
enum ModelStatus {
    static func read() -> Heartbeat.Model {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return Heartbeat.Model(availability: "available", context_size: model.contextSize)
        case .unavailable(let reason):
            let name: String
            switch reason {
            case .deviceNotEligible: name = "deviceNotEligible"
            case .appleIntelligenceNotEnabled: name = "appleIntelligenceNotEnabled"
            case .modelNotReady: name = "modelNotReady"
            @unknown default: name = "modelNotReady"
            }
            return Heartbeat.Model(availability: name)
        }
    }
}

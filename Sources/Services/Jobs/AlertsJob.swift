import Foundation
import SpravaKit

/// The hourly check of what the Health page shows in red when it is off (architecture 3.7, 5.1): whether macOS
/// lets Sprava post notifications, and whether the on-device model is available.
public enum AlertsJob {
    public enum Authorization: String, Sendable {
        case allowed, denied
        case notDetermined = "not_determined"
        case unknownStatus = "unknown_status"
        case noBundle = "no_bundle"
        case timedOut = "timed_out"

        public var allowed: Bool? {
            switch self {
            case .allowed: true
            case .denied: false
            default: nil
            }
        }
    }

    /// A permission check can finish without a grant or denial. Record that it ran, while leaving authorization
    /// unconfirmed. A missing notification identity is idle. A missing callback is a failure.
    public static func run(authorization: Authorization, model: () -> Heartbeat.Model, lastModelSuccess: String?,
                           now: Date) -> (outcome: JobOutcome, alerts: Heartbeat.Alerts?, model: Heartbeat.Model) {
        var status = model()
        status.last_success = lastModelSuccess
        let outcome: JobOutcome = switch authorization {
        case .noBundle: .idle
        case .timedOut: .error(code: "notification_settings_timeout", culprit: nil)
        case .allowed, .denied, .notDetermined, .unknownStatus: .ok
        }
        let alerts = authorization.allowed.map { Heartbeat.Alerts(authorized: $0, checked_at: ISOTime.string(now)) }
        return (outcome, alerts, status)
    }
}

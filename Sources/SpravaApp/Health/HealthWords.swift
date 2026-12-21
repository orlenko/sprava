import Foundation
import ServiceManagement
import Services
import SpravaKit

/// The notice for runtime trouble, the same on every page and first on Health (decisions.md D37): what it says and which
/// of the existing buttons it offers.
struct RuntimeNotice: Equatable {
    let level: NoticeLevel
    let title: String
    var detail: String?
    var restart = false
    var loginItems = false
}

extension HealthModel {
    var backupRetryStatus: String? {
        guard beatGrade == .green, case .success(let beat) = heartbeat,
              let backup = beat.jobs["backup"] else { return nil }
        return JobWords.retryStatus(backup, now: now)
    }

    /// What Health says is wrong outside the job rows, for the support details: never a binder's name.
    var supportProblems: [String] {
        var problems = [notice?.title, staleRuntimeBuild, watcherRepairFailure, locationProblem].compactMap { $0 }
        let failed = backups.filter { $0.error != nil }.count
        if backupConfigured, failed > 0 { problems.append("backups failed for \(failed) binder(s)") }
        if backupSettingsError != nil { problems.append("backup settings cannot be read") }
        if backupStateError != nil { problems.append("backup records cannot be read") }
        if deviceIDError != nil { problems.append("this Mac's device id cannot be read") }
        return problems
    }

    /// Nil while the launch's own starting screen shows the start, and when nothing needs the person.
    var notice: RuntimeNotice? {
        if keeper.launching { return nil }
        if starting {
            return RuntimeNotice(level: .info, title: "Starting Sprava's background part…",
                                 detail: "Binder creation waits until it can answer.")
        }
        if runtimeStatus == .requiresApproval || keeper.state == .needsApproval {
            return RuntimeNotice(level: .needsYou, title: "Sprava's background part is waiting for your approval.",
                                 detail: "Approve it in System Settings › General › Login Items. Changes wait until then.",
                                 loginItems: true)
        }
        if let failure = connectionProblem ?? startFailure {
            return RuntimeNotice(level: .broken, title: failure, restart: true)
        }
        if summary.level == .trouble, let sentence = summary.sentence {
            return RuntimeNotice(level: .broken, title: sentence, detail: summary.detail, restart: summary.restartHelps)
        }
        return nil
    }
}

/// One background job as Health shows it: a plain name, when it last ran, and, when it is not well, what is wrong and
/// whether restarting the background part is what helps. Codes, timings and the breaker go to the support details.
struct JobWords: Equatable {
    let name: String
    let lastRan: String
    /// What is wrong and what to do, when the job is not green.
    var problem: String?
    var restartHelps = false

    static let names: [String: String] = [
        "sentinel": "Checking deadlines",
        "alerts": "Checking notifications and Apple Intelligence",
        "summary": "Sending the daily summary",
        "hub": "Sharing binders with the hub",
        "capture": "Turning new notes into cards",
        "intake": "Reading new documents on this Mac",
        "clerk": "Drafting cards on this Mac",
        "dashboard": "Keeping each binder's dashboard up to date",
        "backup": "Backing up binders",
        "companion": "Sending shown binders to your phones",
    ]

    static func name(_ key: String) -> String {
        names[key] ?? key.replacingOccurrences(of: "_", with: " ")
    }

    static func retryStatus(_ job: Heartbeat.Job, now: Date) -> String? {
        guard let timing = retryTiming(job, now: now) else { return nil }
        if let since = ISOTime.date(job.maintenance_wait_since), job.last_outcome == "skipped" {
            let guidance = now.timeIntervalSince(since) >= HealthGrade.maintenanceGrace
                ? "Check your connection and free space on this Mac. " : ""
            return "Backup maintenance is waiting for files from iCloud. " + guidance + timing
        }
        if job.last_outcome == "error", job.last_error?.code == "backup_maintenance_request_failed" {
            return "Sprava couldn’t request the files it needs from iCloud. Check iCloud Drive and free space on this Mac. " + timing
        }
        if job.last_outcome == "error", job.last_error?.code == "backup_ownership_unverified" {
            return "Sprava couldn’t verify which Mac uses this backup folder. Check that the folder is available. " + timing
        }
        if job.last_outcome == "error", job.last_error?.code == "backup_maintenance_offline" {
            return "Backup maintenance is waiting for files from iCloud. Check your connection and free space on this Mac. You can leave Optimize Mac Storage on. " + timing
        }
        if job.last_outcome == "error", job.last_error?.code == "backup_metadata_offline" {
            return "Sprava needs small files from iCloud to open the backup. If this persists, use Download Now in Finder for config and keys in the backup folder. " + timing
        }
        return timing
    }

    private static func retryTiming(_ job: Heartbeat.Job, now: Date) -> String? {
        guard !job.wedged else { return nil }
        if job.last_outcome == "running", job.breaker == "half_open" || job.consecutive_failures > 0 || job.maintenance_wait_since != nil {
            return "Automatic retry in progress."
        }
        if job.breaker == "open" || job.maintenance_wait_since != nil {
            guard let eligible = ISOTime.date(job.retry_eligible_at) else {
                return "Sprava will try again automatically after a pause."
            }
            if eligible <= now { return "An automatic retry is due." }
            let date: Date.FormatStyle.DateStyle = Calendar.current.isDate(eligible, inSameDayAs: now) ? .omitted : .abbreviated
            return "Sprava can retry automatically after \(eligible.formatted(date: date, time: .standard))."
        }
        if job.breaker == "half_open" { return "An automatic retry is due." }
        if ["error", "timeout"].contains(job.last_outcome) { return "Sprava will try again automatically." }
        return nil
    }

    static func of(_ job: Heartbeat.Job, key: String, grade: HealthGrade, now: Date) -> JobWords {
        let lastRan: String
        if job.last_outcome == "running" {
            let since = ISOTime.date(job.last_start).map { now.timeIntervalSince($0) } ?? 0
            let duration = DateComponentsFormatter()
            duration.unitsStyle = .short
            duration.allowedUnits = since >= 3600 ? [.hour] : [.minute]
            lastRan = since < 60 ? "running now" : "running for \(duration.string(from: since) ?? "a while")"
        } else if let ran = [ISOTime.date(job.last_start), ISOTime.date(job.last_success), ISOTime.date(job.last_idle)]
            .compactMap({ $0 }).max() {
            let relative = RelativeDateTimeFormatter()
            relative.unitsStyle = .short
            lastRan = "last ran \(relative.localizedString(for: min(ran, now), relativeTo: now))"
        } else {
            lastRan = "has not run yet"
        }
        var words = JobWords(name: name(key), lastRan: lastRan)
        if key == "backup", grade == .green, job.maintenance_wait_since != nil {
            words.problem = retryStatus(job, now: now)
        }
        guard grade != .green, grade != .waking, grade != .unknown else { return words }
        if job.wedged {
            words.problem = "Stuck on its current run. Restarting the background part ends it."
            words.restartHelps = true
        } else if let retry = retryStatus(job, now: now) {
            if job.breaker == "open" {
                words.problem = "Paused after repeated failures. " + retry
            } else if job.last_outcome == "error" || job.last_outcome == "timeout" {
                words.problem = (job.last_outcome == "timeout" ? "The last run took too long. " : "The last run failed. ") + retry
            } else {
                words.problem = retry
            }
        } else if job.consecutive_failures > 0 {
            words.problem = "The last failure is still recorded. Sprava will check again on the next run."
        } else if job.last_outcome == "running" {
            // A long first backup or a large document: ending it would lose the run, and the watchdog ends a stuck one.
            words.problem = "Still on its current run, longer than usual. Sprava ends a run that is stuck by itself."
        } else {
            words.problem = "Has not run when it should have. Restarting the background part may help."
            words.restartHelps = true
        }
        return words
    }
}

/// Everything Health used to show in code words, kept whole for a person helping with a problem. Never binder content:
/// a job's culprit is at most 200 characters and never names a binder or a file (architecture 3.7).
enum SupportDetails {
    /// `problems` are what the page says is wrong, without binder names, so the copy says what the trouble was.
    static func text(heartbeat: Result<Heartbeat, Heartbeat.ReadError>, registration: String, startsToday: Int,
                     refusals: [String], watchRecord: String?, problems: [String] = [], appNotificationsAllowed: Bool? = nil) -> String {
        var lines = problems.map { "Problem: \($0)" }
        lines.append("Registration: \(registration)")
        if let appNotificationsAllowed {
            lines.append("App notifications: \(appNotificationsAllowed ? "allowed" : "denied")")
        }
        switch heartbeat {
        case .failure(let error):
            lines.append("Heartbeat: \(error == .missing ? "missing" : "unreadable")")
        case .success(let beat):
            var runtime = "pid \(beat.pid) · build \(beat.build) · restarts today \(max(beat.restarts_today ?? 0, startsToday - 1))"
            if beat.lease.duplicates_refused_today > 0 {
                runtime += " · duplicate starts refused \(beat.lease.duplicates_refused_today)"
            }
            lines.append(runtime)
            lines.append("Started \(beat.started_at) · last heartbeat \(beat.beat_at)"
                + (beat.last_wake_at.map { " · last wake \($0)" } ?? ""))
            if let model = beat.model {
                lines.append("Model: \(model.availability)" + (model.context_size.map { " · context \($0) tokens" } ?? ""))
            }
            if let alerts = beat.alerts {
                lines.append("Background notifications: \(alerts.authorized ? "allowed" : "denied") · checked \(alerts.checked_at)")
            } else {
                lines.append("Background notifications: permission unconfirmed")
            }
            for key in beat.jobs.keys.sorted() {
                lines.append("\(key): " + job(beat.jobs[key]!))
            }
        }
        if let watchRecord { lines.append("Outside watcher: \(watchRecord)") }
        lines.append(contentsOf: refusals.map { "Refused: \($0)" })
        return lines.joined(separator: "\n")
    }

    static func job(_ job: Heartbeat.Job) -> String {
        var parts: [String] = [job.last_outcome]
        parts.append(job.last_success.map { "last success \($0)" } ?? "no success yet")
        if job.breaker != "closed" { parts.append("breaker \(job.breaker.replacingOccurrences(of: "_", with: "-"))") }
        if let since = job.maintenance_wait_since { parts.append("maintenance waiting for iCloud since \(since)") }
        if let retry = job.retry_eligible_at { parts.append("retry eligible at \(retry)") }
        if job.wedged { parts.append("wedged") }
        if job.consecutive_failures > 0 { parts.append("failures in a row \(job.consecutive_failures)") }
        if let error = job.last_error, job.consecutive_failures > 0 {
            parts.append("\(error.code)" + (error.culprit.map { ": \($0)" } ?? ""))
        }
        if let median = job.median_ms {
            parts.append("median \(median) ms · slowest \(job.slowest_of_twenty_ms ?? median) ms")
        }
        return parts.joined(separator: " · ")
    }

    static func registration(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "requires approval"
        case .notFound: "not found"
        @unknown default: "unknown"
        }
    }
}

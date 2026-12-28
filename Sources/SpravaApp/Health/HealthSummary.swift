import Foundation
import Services
import SpravaKit

/// The sidebar's status line and the notice on every page (decisions.md D37), from what the Health page shows. A running
/// process is not enough to say Running: a stopped job or a failed backup is something breaking too. What a person may
/// leave as it is, such as backup never set up, does not change the line.
struct HealthSummary: Equatable {
    enum Level: Equatable { case running, waking, starting, needsYou, trouble }

    struct Facts: Equatable {
        var starting = false
        var needsApproval = false
        var startFailed = false
        var misplaced = false
        var runtime = HealthGrade.green
        var jobs: [HealthGrade] = []
        /// A job is stuck on its current run while the process still beats: restarting the background part ends it.
        var wedgedJob = false
        var backupFailed = false
        var backupOld = false
        var backupVeryOld = false
        var backupSettingsUnreadable = false
        var backupStateUnreadable = false
        var alertsOff = false
        var otherFindings = false
    }

    let level: Level
    let word: String
    /// What the notice on every page says, for trouble.
    var sentence: String?
    var detail: String?
    /// Whether restarting the background part is what could help.
    var restartHelps = false

    static func of(_ facts: Facts) -> HealthSummary {
        if facts.starting { return HealthSummary(level: .starting, word: "Starting…") }
        if facts.needsApproval { return HealthSummary(level: .needsYou, word: "Needs your approval") }
        if facts.startFailed {
            return HealthSummary(level: .trouble, word: "Trouble", sentence: "Sprava's background part could not be started.",
                                 restartHelps: true)
        }
        switch facts.runtime {
        case .red, .unknown:
            return HealthSummary(level: .trouble, word: facts.runtime == .red ? "Trouble" : "Not running",
                                 sentence: "Sprava's background part has stopped or is not answering.",
                                 detail: "New notes and files wait, and reminders do not fire, until it runs again.",
                                 restartHelps: true)
        default: break
        }
        if let trouble = worst(facts) {
            // A stuck job ends when the background part restarts, so the notice on every page offers it, as the job's line
            // on Health does (#572). A job paused after failures retries by itself, and a restart does not help it.
            return HealthSummary(level: .trouble, word: "Trouble", sentence: trouble,
                                 detail: facts.wedgedJob ? "A job is stuck on its current run. Restarting the background part ends it." : nil,
                                 restartHelps: facts.wedgedJob)
        }
        if facts.runtime == .amber { return HealthSummary(level: .needsYou, word: "May be stuck") }
        if facts.jobs.contains(.amber) || facts.backupOld || facts.alertsOff || facts.otherFindings
            || facts.misplaced {
            return HealthSummary(level: .needsYou, word: "Needs a look")
        }
        if facts.runtime == .waking { return HealthSummary(level: .waking, word: "Waking up") }
        return HealthSummary(level: .running, word: "Running")
    }

    private static func worst(_ facts: Facts) -> String? {
        let stopped = facts.jobs.filter { $0 == .red }.count
        if stopped == 1 { return "One of Sprava's background jobs has stopped working." }
        if stopped > 1 { return "\(stopped) of Sprava's background jobs have stopped working." }
        if facts.backupFailed { return "A backup failed." }
        if facts.backupSettingsUnreadable { return "Backup settings cannot be read." }
        if facts.backupStateUnreadable { return "Backup records cannot be read, so Sprava cannot tell when each binder was last backed up." }
        if facts.backupVeryOld { return "A binder has not been backed up for more than a week." }
        return nil
    }
}

/// One thing that makes the status line say "Needs a look": what it is, and what to do about it when there is more to say.
struct HealthLook: Equatable {
    let text: String
    var next: String?
}

extension Doctor.Finding {
    /// Whether the finding changes the status line. The app reads the checks without the hub folder or lifeproj's
    /// registry, so the two that say those checks could not run would be there for everyone with an adopted binder,
    /// and are left to the Checks on the Health page (#573).
    var needsLook: Bool { level == .fix && (binder != nil || !unavailableCheck) }
}

extension HealthModel {
    /// One binder's backup, for its dot on the Health page and for the status line, so the two always agree: amber after
    /// 48 hours, red after 7 days (architecture 3.4). A binder not backed up yet has no age: a backup newly set up is not a
    /// failure. With backup not set up, a record left from an earlier setup says nothing.
    func grade(_ line: HealthSnapshot.BackupLine) -> HealthGrade {
        guard backupConfigured else { return .unknown }
        if line.error != nil || backupStateError != nil { return .red }
        guard let at = line.at else { return .unknown }
        let age = now.timeIntervalSince(at)
        return age > 7 * 86_400 ? .red : age > 48 * 3600 ? .amber : .green
    }

    var summaryFacts: HealthSummary.Facts {
        var facts = HealthSummary.Facts()
        // At launch nothing has been read yet: the starting screen covers this, and it is not "Not running".
        facts.starting = starting || keeper.launching
        facts.needsApproval = runtimeStatus == .requiresApproval || keeper.state == .needsApproval
        facts.startFailed = startFailure != nil
        facts.misplaced = locationProblem != nil
        facts.runtime = statusGrade
        facts.alertsOff = appNotificationsAllowed == false
        if case .success(let beat) = heartbeat {
            let started = ISOTime.date(beat.started_at) ?? now
            let wake = [lastWake, ISOTime.date(beat.last_wake_at)].compactMap { $0 }.max()
            facts.jobs = beat.jobs.map { HealthGrade.job($0.value, key: $0.key, startedAt: started, lastWake: wake, now: now) }
            facts.wedgedJob = beat.jobs.values.contains { $0.wedged }
            facts.alertsOff = facts.alertsOff || beat.alerts?.authorized == false
        }
        facts.backupSettingsUnreadable = backupSettingsError != nil
        facts.backupFailed = backupConfigured && backups.contains { $0.error != nil }
        facts.backupStateUnreadable = backupConfigured && backupStateError != nil
        let grades = backups.map(grade)
        facts.backupVeryOld = !facts.backupFailed && !facts.backupStateUnreadable && grades.contains(.red)
        facts.backupOld = grades.contains(.amber)
        facts.otherFindings = findings.contains(where: \.needsLook) || deviceIDError != nil
            || watcherRepairFailure != nil || staleRuntimeBuild != nil
        return facts
    }

    /// Everything that makes the line say "Needs a look", for the top of the Health page: whatever `summaryFacts` counts
    /// towards those words has its own entry here. `location` is apart for the tests, which run outside an app bundle.
    func looks(location: String?) -> [HealthLook] {
        var looks: [HealthLook] = []
        if let location, notice?.title != location { looks.append(HealthLook(text: location)) }
        looks += [staleRuntimeBuild, watcherRepairFailure].compactMap { $0 }.map { HealthLook(text: $0) }
        if case .success(let beat) = heartbeat {
            let started = ISOTime.date(beat.started_at) ?? now
            let wake = [lastWake, ISOTime.date(beat.last_wake_at)].compactMap { $0 }.max()
            for key in beat.jobs.keys.sorted() {
                guard let job = beat.jobs[key], HealthGrade.job(job, key: key, startedAt: started, lastWake: wake, now: now) == .amber else { continue }
                let words = JobWords.of(job, key: key, grade: .amber, now: now)
                looks.append(HealthLook(text: words.name + ": " + words.lastRan, next: words.problem))
            }
        }
        if summaryFacts.alertsOff {
            looks.append(HealthLook(text: "Notifications are off for Sprava, so its reminders may not reach you.",
                                    next: "Turn them on in System Settings › Notifications › Sprava."))
        }
        for line in backups where grade(line) == .amber {
            looks.append(HealthLook(text: "\(line.name): " + (line.at.map { "backed up \($0.formatted(.relative(presentation: .named)))" } ?? "not backed up yet"),
                                    next: "If this stays, see Backup below."))
        }
        if let error = deviceIDError { looks.append(HealthLook(text: "This Mac's device id cannot be read: \(error)")) }
        looks += findings.filter(\.needsLook).map { HealthLook(text: $0.sentence, next: $0.next) }
        return looks
    }

    var summary: HealthSummary { .of(summaryFacts) }
}

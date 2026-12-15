import Foundation
import Synchronization

/// One instance per run, including work inherited by child tasks. Only fixed labels can reach the log.
public final class JobActivity: Sendable {
    enum Phase: String {
        case other
        case shelfSettings = "shelf_settings"
        case shelfRead = "shelf_read"
        case commandWait = "command_wait"
        case commandWork = "command_work"
    }

    @TaskLocal static var current: JobActivity?
    private let phase = Mutex(Phase.other)
    public var label: String { phase.withLock { $0.rawValue } }

    public func track<T>(_ body: () throws -> T) rethrows -> T {
        try Self.$current.withValue(self, operation: body)
    }

    /// Never hold a lock during a possibly blocking call. The watchdog must be able to read this.
    static func during<T>(_ step: Phase, _ body: () throws -> T) rethrows -> T {
        guard let activity = current else { return try body() }
        let previous = activity.phase.withLock { old in
            defer { old = step }
            return old
        }
        defer { activity.phase.withLock { $0 = previous } }
        return try body()
    }
}

/// What the watchdog reads: the tick and when each running job started, behind a lock of its own. Start times
/// are on a clock that stops while the Mac sleeps, so a job the Mac slept through is not counted as wedged.
public final class WatchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 0
    private var running: [String: (start: Duration, activity: JobActivity)] = [:]
    /// nil for a job with no wall-clock limit (`JobSpec.budget`); a key not listed gets one second.
    private let budgets: [String: Duration?]
    /// Awake time since an arbitrary origin (tests pass their own).
    private let awake: @Sendable () -> Duration

    public static let origin = SuspendingClock.now

    public init(budgets: [String: Duration?], awake: @escaping @Sendable () -> Duration = { WatchBox.origin.duration(to: SuspendingClock.now) }) {
        self.budgets = budgets
        self.awake = awake
    }

    public func beat(_ t: UInt64) { lock.lock(); tick = t; lock.unlock() }
    @discardableResult
    public func started(_ key: String) -> JobActivity {
        let now = awake(), activity = JobActivity()
        lock.withLock { running[key] = (now, activity) }
        return activity
    }

    public func phase(_ key: String) -> String {
        let activity = lock.withLock { running[key]?.activity }
        return activity?.label ?? "finished"
    }
    public func finished(_ key: String) { lock.lock(); running[key] = nil; lock.unlock() }

    /// How long a running job has been running, in awake time.
    public func runningFor(_ key: String) -> Duration? {
        let now = awake()
        lock.lock()
        defer { lock.unlock() }
        return running[key].map { now - $0.start }
    }

    /// The tick, and a job running longer than twice its budget plus 10 minutes of awake time. A job with no budget
    /// is never wedged by its time: it stops itself when it makes no progress.
    public func read() -> (UInt64, String?) {
        let now = awake()
        lock.lock()
        defer { lock.unlock() }
        for (key, run) in running {
            guard let budget = budgets[key, default: .seconds(1)].map({ max($0, .seconds(1)) }) else { continue }
            if now - run.start > budget * 2 + .seconds(600) { return (tick, key) }
        }
        return (tick, nil)
    }
}


import Darwin
import Foundation
import SpravaKit

/// One Codex session of a binder, a turn at a time (decisions.md D62). Each turn is one run of the CLI through the
/// person's router: the line goes in on standard input, the events come out as JSON lines (`CodexEvents`), and the
/// CLI ends with the turn. A later turn names the thread the first one started.
///
/// It reports as a Claude turn does, with the same failures: a limit before anything ran, a limit part way, a
/// router that started nothing, a stop by the person. Nothing the CLI or the model prints becomes an error's text.
package final class CodexTurn: @unchecked Sendable {
    package typealias Failure = ClaudeReadOnlyTurn.Failure
    package typealias Reply = ClaudeReadOnlyTurn.Reply

    private let router: ClaudeReadLaunch.Router
    private let sessionID: UUID
    private let policy: String, folder: URL, variables: [String: String], model: String?
    private let appTools: ClaudeAppTools?
    private let limits: TurnSupervisorLimits
    /// How long the CLI has to end by itself after it said the turn completed.
    private let lingering: Duration
    private let onSpawn: @Sendable (pid_t) throws -> Void
    private let onThread: @Sendable (String) -> Void
    private let lock = NSLock()
    private var active: UUID?
    private var stopped = false
    private var quarantined = false
    private var thread: String?
    private var socket: AgentToolSocket?
    private var context: (used: Int, window: Int?)?
    private var activity: ClaudeTurnActivity?
    private var searched = 0
    private var started: [String] = []

    /// `thread` is the thread an earlier turn of this session started, when the caller kept it; `onThread` is told
    /// the thread a first turn starts, to keep. `appTools` are Sprava's own tools, served for the session's life.
    package init(router: ClaudeReadLaunch.Router, sessionID: UUID, thread: String? = nil, policy: String, folder: URL, variables: [String: String] = [:],
                 model: String? = nil, appTools: ClaudeAppTools? = nil, limits: TurnSupervisorLimits, lingering: Duration = .seconds(10),
                 onSpawn: @escaping @Sendable (pid_t) throws -> Void = { _ in }, onThread: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.router = router; self.sessionID = sessionID; self.thread = thread; self.policy = policy; self.folder = folder; self.variables = variables
        self.model = model; self.appTools = appTools; self.limits = limits; self.lingering = lingering; self.onSpawn = onSpawn; self.onThread = onThread
        // Refused here, before a turn is promised, when the launch could not be made at all.
        _ = try CodexLaunch.plan(router: router, sessionID: sessionID, thread: thread, policy: policy, folder: folder, variables: variables, model: model)
    }
    deinit { socket?.close() }

    /// `resume` continues the thread of this session's earlier turn; with none known the session has to start again
    /// from the saved conversation.
    package func run(_ text: String, resume: Bool) async throws -> Reply {
        let id = UUID()
        let continued: String? = try lock.withLock {
            guard active == nil, !quarantined else { throw Failure.busy }
            guard !resume || thread != nil else { throw Failure.replacementRequired }
            active = id; stopped = false; activity = ClaudeTurnActivity()
            return resume ? thread : nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let result = Result { try perform(text, thread: continued, id: id) }
                    lock.withLock { activity = nil; if active == id { active = nil } }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { [self] in lock.withLock { if active == id { stopped = true } } }
    }

    package func stop() { lock.withLock { if active != nil { stopped = true } } }
    /// The session is over for the caller: Sprava's tools stop answering.
    package func end() { lock.withLock { let was = socket; socket = nil; return was }?.close() }
    package var processExitConfirmed: Bool { lock.withLock { active == nil && !quarantined } }
    package var lastContext: (used: Int, window: Int?)? { lock.withLock { context } }
    package var currentActivity: ClaudeTurnActivity? { lock.withLock { activity } }
    package var lastSearches: Int { lock.withLock { searched } }
    package var lastRan: [String] { lock.withLock { started } }
    /// The thread this session's turns continue; nil before the first one has started it.
    package var currentThread: String? { lock.withLock { thread } }
    private func isStopped(_ id: UUID) -> Bool { lock.withLock { active == id && stopped } }

    private func perform(_ text: String, thread: String?, id: UUID) throws -> Reply {
        // Sprava's tools answer while this turn runs and is not stopped. The socket lives as long as the session.
        let served: String?
        do {
            served = try appTools.map { tools in
                try lock.withLock {
                    if socket == nil { socket = try AgentToolSocket(tools: tools, open: { [weak self] in self?.lock.withLock { self?.active != nil && self?.stopped == false } ?? false }) }
                    return socket!.path
                }
            }
        } catch { throw Failure.startFailed }
        let launch: ClaudeReadOnlyTurn.Launch
        do {
            launch = try CodexLaunch.plan(router: router, sessionID: sessionID, thread: thread, policy: policy, folder: folder, variables: variables,
                                          model: model, appTools: appTools, socket: served, onSpawn: onSpawn)
        } catch { throw Failure.startFailed }
        let child = try ClaudeTurnProcess(launch, resume: false, sessionArgument: false)
        var replied = false
        let following = AgentContainment.follow(session: sessionID, root: child.pid)
        defer {
            if !child.finish() { lock.withLock { quarantined = true } }
            following.stop()
            // A turn that reached its reply leaves what its commands still run; any other end ends all of it.
            if !replied, !AgentContainment.sweep(session: sessionID) { lock.withLock { quarantined = true } }
        }
        do { try launch.onSpawn(child.pid) } catch { throw Failure.startFailed }
        var decoder = try AgentJSONLines(maximumLineBytes: 16 * 1024 * 1024) // An event holds a command's output.
        var events = CodexEvents()
        var supervisor = TurnSupervisorPolicy(limits: limits)
        let clock = ContinuousClock(), began = ContinuousClock.now
        let outgoing = Data(text.utf8)
        var offset = 0, outputBytes = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        var diagnosticOpen = true, outputOpen = true
        func completeStoppedProcess() throws -> Reply {
            guard child.finish() else { lock.withLock { quarantined = true }; throw Failure.exitUnconfirmed }
            if supervisor.stopCause == .person { return .interrupted }
            throw Failure.deadline
        }
        /// How the CLI's end reads when it never said the turn completed.
        func earlyEnd() -> Failure {
            // A router that started nothing says why by its exit code, and has printed no event.
            if events.thread == nil, child.finish(), let refusal = ClaudeReadOnlyTurn.routerRefusal(child.exitCode) { return refusal }
            return events.failure ?? .endedWithoutResult
        }
        // When the CLI said the turn completed. It ends by itself then; one that does not is ended, and the reply stands.
        var completedAt: Duration?, ending = false
        while outputOpen {
            let elapsed = began.duration(to: clock.now)
            if let completedAt, events.reply != nil {
                if elapsed - completedAt >= lingering + .seconds(5) { child.signal(SIGKILL); break }
                if elapsed - completedAt >= lingering, !ending { ending = true; child.signal(SIGTERM) }
            }
            for intent in completedAt != nil && events.reply != nil ? [] : isStopped(id) ? supervisor.stop(at: elapsed) : supervisor.tick(at: elapsed) {
                switch intent {
                // The CLI has no word for "stop this turn" on a run like this one: it is asked to end, then made to.
                case .interrupt, .terminate: child.signal(SIGTERM)
                case .kill:
                    child.signal(SIGKILL)
                    return try completeStoppedProcess()
                }
            }
            var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: diagnosticOpen ? child.error : -1, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: child.input, events: child.input >= 0 ? Int16(POLLOUT) : 0, revents: 0)]
            let polled = poll(&polls, nfds_t(polls.count), 50)
            if polled < 0, errno != EINTR { throw Failure.engineFailed }
            if child.input >= 0, polls[2].revents & Int16(POLLOUT | POLLHUP | POLLERR) != 0 {
                var ended = offset >= outgoing.count
                if !ended {
                    let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                    if count > 0 { offset += count; ended = offset >= outgoing.count }
                    // The CLI, or a router that started nothing, closed its input: how it ended is read below.
                    else if count == 0 || (errno != EAGAIN && errno != EINTR) { ended = true }
                }
                // The line's end is the input's end: the CLI reads it whole before it starts.
                if ended { close(child.input); child.input = -1 }
            }
            for index in 0..<2 where polls[index].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(polls[index].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    outputBytes += count
                    guard outputBytes <= 256 * 1024 * 1024 else { throw Failure.outputLimit }
                    guard index == 0 else { continue } // What the CLI says beside its events is counted and dropped.
                    do {
                        try decoder.append(Data(buffer.prefix(count))) { value in
                            let known = events.thread
                            try events.receive(value)
                            if known == nil, let started = events.thread {
                                lock.withLock { self.thread = started }
                                onThread(started)
                            }
                            lock.withLock { activity = events.activity }
                            let now = began.duration(to: clock.now)
                            if events.completed, completedAt == nil { completedAt = now }
                            _ = supervisor.event(at: now)
                        }
                    } catch let failure as Failure { throw failure }
                    catch { throw Failure.protocolMismatch }
                } else if count == 0, index == 0 {
                    outputOpen = false
                } else if count == 0, index == 1 {
                    diagnosticOpen = false
                } else if count < 0, errno != EAGAIN, errno != EINTR {
                    throw Failure.engineFailed
                }
            }
        }
        if supervisor.stopCause != nil { return try completeStoppedProcess() }
        if !ending { do { try decoder.finish() } catch { throw Failure.protocolMismatch } }
        if let used = events.contextTokens { lock.withLock { context = (used, nil) } }
        lock.withLock { searched = events.activity.searches; started = events.activity.ran }
        guard child.finish() else { lock.withLock { quarantined = true }; throw Failure.exitUnconfirmed }
        guard events.completed else {
            if isStopped(id) { return .interrupted }
            throw earlyEnd()
        }
        // A reply the CLI finished is the person's, also when Stop came after it or the CLI had to be ended.
        guard ending || child.successfulExit, let reply = events.reply else { throw events.failure ?? Failure.engineFailed }
        supervisor.turnFinished(at: began.duration(to: clock.now), succeeded: true)
        replied = true
        return .text(reply)
    }
}

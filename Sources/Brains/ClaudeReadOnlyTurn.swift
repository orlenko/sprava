import Darwin
import Foundation
import SpravaKit

/// One tool-free Claude turn, then confirmed process exit; the native session can be resumed on the next turn.
/// Only trusted runtime code may construct a launch: pinned binary, isolated home/auth, empty tools and MCP,
/// effective startup/confinement checks, and current binder consent remain its prerequisites (§11.1).
/// No runtime registration here. This read/draft transport cannot authorize or apply an operation.
package final class ClaudeReadOnlyTurn: @unchecked Sendable {
    package enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case busy, startFailed, protocolMismatch, authentication, authenticationMidTurn, usageLimit, usageLimitMidTurn, engineFailed, endedWithoutResult, outputLimit, deadline, exitUnconfirmed, replacementRequired
        /// The person's router started nothing: no account of theirs has quota now, or it has nothing to start
        /// (no account, no CLI, a setting of its own). Its exit codes 75 and 78 (aiq's machine interface).
        case routerNoQuota, routerRefused, routerAccountUnavailable
        package var description: String {
            switch self {
            case .busy: "Claude is already answering in this session."
            case .startFailed: "Claude could not be started."
            case .protocolMismatch: "Claude did not match the verified session protocol."
            case .authentication, .authenticationMidTurn: "Claude rejected the subscription token."
            case .usageLimit: "This Claude account has reached a usage limit."
            case .usageLimitMidTurn: "This Claude account reached a usage limit part way through."
            case .engineFailed: "Claude could not finish this request."
            case .endedWithoutResult: "Claude stopped before completing its reply."
            case .outputLimit: "Claude's reply exceeded the conversation limit."
            case .deadline: "Claude did not finish within the conversation deadline."
            case .exitUnconfirmed: "Claude has not confirmed that its process stopped."
            case .replacementRequired: "This conversation needs a fresh session from the saved app history."
            case .routerNoQuota: "None of your Claude accounts has quota now."
            case .routerRefused: "aiq could not start Claude."
            case .routerAccountUnavailable: "The selected aiq account became unavailable before launch."
            }
        }
    }
    package enum Reply: Sendable, Equatable { case text(String), interrupted }
    /// What a router's own exit code says (aiq's machine interface): 75, nothing is available now; 78, there is
    /// nothing to start and a person has to change something. Any other code is the CLI's own.
    static func routerRefusal(_ code: Int32?) -> Failure? { code == 75 ? .routerNoQuota : code == 78 ? .routerRefused : nil }
    /// Nothing here is decoded from a model request. Environment is explicit; it is never inherited.
    package struct Launch: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        let directory: URL
        let sessionID: UUID
        let onSpawn: @Sendable (pid_t) throws -> Void
        /// The tools this launch offers; empty for a tool-free one, whose frames may then name no tool at all.
        let tools: Set<String>
        /// Handed to the child on `ClaudeTurnProcess.secretDescriptor`, never through its environment.
        let secret: String?
        /// Sprava's own tools, which it answers on this launch's pipe.
        let appTools: ClaudeAppTools?
        /// Whether the executable is the person's router, which becomes the CLI or refuses with a code of its own.
        let routed: Bool
        package init(executable: URL, arguments: [String], environment: [String: String], directory: URL, sessionID: UUID,
                     tools: Set<String> = [], secret: String? = nil, appTools: ClaudeAppTools? = nil, routed: Bool = false,
                     onSpawn: @escaping @Sendable (pid_t) throws -> Void = { _ in }) {
            self.executable = executable; self.arguments = arguments; self.environment = environment
            self.directory = directory; self.sessionID = sessionID; self.tools = tools; self.secret = secret; self.appTools = appTools
            self.routed = routed; self.onSpawn = onSpawn
        }
        package var description: String { "<Claude read-only launch>" }
        package var debugDescription: String { description }
    }
    private let launch: Launch
    private let limits: TurnSupervisorLimits
    private let lock = NSLock()
    private var active: UUID?
    private var stopped = false
    private var quarantined = false
    private var replacementRequired = false

    package init(launch: Launch, limits: TurnSupervisorLimits) { self.launch = launch; self.limits = limits }

    /// Callers durably accept the person's exact line BEFORE sending. Returned text is not proof of a change.
    /// A failed/forced turn is never retried automatically. Only canonical app history can seed its replacement.
    package func run(_ text: String, resume: Bool) async throws -> Reply {
        let frame = try ClaudeInputFrames.userLine(text, sessionID: launch.sessionID)
        let id = UUID()
        try lock.withLock {
            guard !quarantined else { throw Failure.exitUnconfirmed }
            guard !replacementRequired else { throw Failure.replacementRequired }
            guard active == nil else { throw Failure.busy }
            active = id; stopped = false
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let result = Result { try perform(text, frame: frame, resume: resume, id: id) }
                    lock.withLock {
                        searched = activity?.searches ?? 0
                        started = activity?.ran ?? []
                        activity = nil
                        if case .failure = result { replacementRequired = true }
                        if case .success(.interrupted) = result { replacementRequired = true }
                        if active == id { active = nil }
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { [self] in requestStop(id) }
    }

    /// Stop is repeatable and only applies to the current reservation; dropping a UI stream is not Stop.
    package func stop() { lock.withLock { if active != nil { stopped = true } } }
    /// A process reservation is released only after the owner confirms exit, including on failure.
    package var processExitConfirmed: Bool { lock.withLock { active == nil && !quarantined } }
    /// How full the session was at this turn's last model request, when the CLI said.
    package var lastContext: (used: Int, window: Int?)? { lock.withLock { context } }
    private var context: (used: Int, window: Int?)?
    /// What the turn running now is doing, for the person's status line; nil between turns.
    package var currentActivity: ClaudeTurnActivity? { lock.withLock { activity } }
    /// How many times the last finished turn searched the web, for its summary line.
    package var lastSearches: Int { lock.withLock { searched } }
    private var searched = 0
    /// The files the last finished turn's commands started, as written, for counting script runs.
    package var lastRan: [String] { lock.withLock { started } }
    private var started: [String] = []
    private var activity: ClaudeTurnActivity?
    private func requestStop(_ id: UUID) { lock.withLock { if active == id { stopped = true } } }
    private func isStopped(_ id: UUID) -> Bool { lock.withLock { active == id && stopped } }

    private func perform(_ text: String, frame: Data, resume: Bool, id: UUID) throws -> Reply {
        let child = try ClaudeTurnProcess(launch, resume: resume)
        // A turn that reached its reply leaves what its commands still run (AgentContainment). Any other end, a Stop or
        // a failure, ends all of it before the turn counts as over, earlier turns' work included: the session is given up then.
        var replied = false
        // What the turn's process starts is learned while it runs, so a command it leaves running is found later.
        let following = launch.tools.isEmpty ? nil : AgentContainment.follow(session: launch.sessionID, root: child.pid)
        defer {
            if !child.finish() { lock.withLock { quarantined = true } }
            following?.stop()
            if !launch.tools.isEmpty, !replied, !AgentContainment.sweep(session: launch.sessionID) { lock.withLock { quarantined = true } }
        }
        // Persist the worker identity BEFORE any person line can enter its stdin. A failed journal
        // callback reaps this child without submitting the line; it must never become an untracked turn.
        do { try launch.onSpawn(child.pid) } catch { throw Failure.startFailed }
        var decoder = try AgentJSONLines(maximumLineBytes: 2 * 1024 * 1024)
        var frames = ClaudeReadOnlyFrames(sessionID: launch.sessionID, original: text, tools: launch.tools,
                                          appTools: launch.appTools != nil, canRetrySignIn: launch.routed)
        var supervisor = TurnSupervisorPolicy(limits: limits)
        let clock = ContinuousClock(), started = ContinuousClock.now
        var outgoing = frame, offset = 0, outputBytes = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        var diagnosticOpen = true
        var pending: [TurnSupervisorPolicy.Intent] = []
        func completeStoppedProcess() throws -> Reply {
            guard child.finish() else { lock.withLock { quarantined = true }; throw Failure.exitUnconfirmed }
            if supervisor.stopCause == .person { return .interrupted }
            throw Failure.deadline
        }
        while !frames.ended {
            let elapsed = started.duration(to: clock.now)
            let intents = pending + (isStopped(id) ? supervisor.stop(at: elapsed) : supervisor.tick(at: elapsed))
            pending = []
            for intent in intents {
                switch intent {
                case .interrupt:
                    // Never splice control JSON into a partially written user frame.
                    let request = UUID(); frames.interruptID = request
                    outgoing.append(try ClaudeInputFrames.interrupt(requestID: request))
                case .terminate: child.signal(SIGTERM)
                case .kill:
                    child.signal(SIGKILL)
                    return try completeStoppedProcess()
                }
            }
            var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: diagnosticOpen ? child.error : -1, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: child.input, events: offset < outgoing.count ? Int16(POLLOUT) : 0, revents: 0)]
            let polled = poll(&polls, nfds_t(polls.count), 50)
            if polled < 0, errno != EINTR { throw Failure.engineFailed }
            if polls[2].revents & Int16(POLLOUT) != 0, offset < outgoing.count {
                let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                if count > 0 { offset += count }
                else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    // A router that started nothing has closed the pipe a long line was still going into.
                    if launch.routed, !frames.initialized, child.finish(), let refusal = child.routerRefusal { throw refusal }
                    throw Failure.engineFailed
                }
            }
            for index in 0..<2 where polls[index].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                let count = child.read(polls[index].fd, into: &buffer)
                if count > 0 {
                    outputBytes += count
                    // Tool results flow through here too, so a working turn may say far more than a reply.
                    guard outputBytes <= (launch.tools.isEmpty ? 8 : 64) * 1024 * 1024 else { throw Failure.outputLimit }
                    if index == 0 {
                        do {
                            try decoder.appendUntil(Data(buffer.prefix(count))) { value in
                                try frames.receive(value)
                                lock.withLock { activity = frames.activity }
                                // Valid frames only. The overall deadline still bounds a chatty engine.
                                pending += supervisor.event(at: started.duration(to: clock.now))
                                // A background completion can start another CLI turn in this same read.
                                // Its init, including a split line, is not part of the person's answer.
                                return frames.ended && frames.backgroundTaskStarted
                            }
                        } catch let failure as Failure { throw failure }
                        catch { throw Failure.protocolMismatch }
                        // Each is answered before the next read. A tool does a short write on the binder's command queue.
                        let open = frames.turnOpen && !isStopped(id)
                        for request in frames.takeToolRequests() {
                            guard let response = launch.appTools?.answer(request.message, open: open) else { throw Failure.protocolMismatch }
                            outgoing.append(try ClaudeInputFrames.toolResponse(requestID: request.id, response: response))
                        }
                    } // stderr is counted, discarded, and never turned into an error/log message.
                } else if count == 0, index == 0, !frames.ended {
                    if supervisor.stopCause != nil { return try completeStoppedProcess() }
                    // A router that started nothing says why by its exit code, and has printed no frame.
                    if launch.routed, !frames.initialized, child.finish(), let refusal = child.routerRefusal { throw refusal }
                    throw Failure.endedWithoutResult
                } else if count == 0, index == 1 {
                    diagnosticOpen = false
                } else if count < 0, errno != EAGAIN, errno != EINTR {
                    throw Failure.engineFailed
                }
            }
        }
        do { try decoder.finish() } catch { throw Failure.protocolMismatch }
        if isStopped(id) { _ = supervisor.stop(at: started.duration(to: clock.now)) }
        if let used = frames.contextTokens { lock.withLock { context = (used, frames.contextWindow) } }
        supervisor.turnFinished(at: started.duration(to: clock.now), succeeded: frames.reply != nil)
        guard child.finish() else { lock.withLock { quarantined = true }; throw Failure.exitUnconfirmed }
        if isStopped(id) { return .interrupted }
        if supervisor.phase == .terminating || supervisor.phase == .killing { return try completeStoppedProcess() }
        // Closing stdin does not prevent a queued task notification from starting a follow-up.
        // Only our own teardown of that process can stand in for a clean exit after a valid reply.
        let endedFollowUp = frames.backgroundTaskStarted && frames.reply != nil && child.signalledDuringCleanup
        guard child.successfulExit || endedFollowUp else {
            if supervisor.stopCause == .person { return .interrupted }
            throw Failure.engineFailed
        }
        switch supervisor.outcome {
        case .interrupted: return .interrupted
        case .replied:
            guard let reply = frames.reply else { throw Failure.engineFailed }
            replied = true
            return .text(reply)
        default: throw frames.reply == nil ? Failure.engineFailed : Failure.deadline
        }
    }
}

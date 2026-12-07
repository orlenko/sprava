import Darwin
import Foundation
import SpravaKit

/// Drives one ACP prompt over a fresh subprocess. The binder's native conversation ID can be resumed on later
/// turns, while the app-tools socket and process supervision belong to the current turn.
package final class AntigravityTurn: @unchecked Sendable {
    package typealias Failure = ClaudeReadOnlyTurn.Failure
    package typealias Reply = ClaudeReadOnlyTurn.Reply

    private let router: ClaudeReadLaunch.Router
    private let directory: URL
    private let environment: [String: String]
    private let sessionID: UUID
    private let previous: String?
    private let model: String
    private let policy: String
    private let tools: ClaudeAppTools?
    private let limits: TurnSupervisorLimits
    private let onSpawn: @Sendable (pid_t) throws -> Void
    private let onSession: @Sendable (String) -> Void
    private let lock = NSLock()
    private var active: UUID?
    private var stopped = false
    private var quarantined = false
    private var activity: ClaudeTurnActivity?
    private var context: (used: Int, window: Int?)?

    package init(router: ClaudeReadLaunch.Router, sessionID: UUID, previous: String?, model: String,
                 policy: String, directory: URL, environment: [String: String], tools: ClaudeAppTools?,
                 limits: TurnSupervisorLimits, onSpawn: @escaping @Sendable (pid_t) throws -> Void,
                 onSession: @escaping @Sendable (String) -> Void) {
        self.router = router
        self.directory = directory
        self.sessionID = sessionID
        self.previous = previous
        self.model = model
        self.policy = policy
        self.environment = environment
        self.tools = tools
        self.limits = limits
        self.onSpawn = onSpawn
        self.onSession = onSession
    }

    package func run(_ text: String, resume: Bool) async throws -> Reply {
        let id = UUID()
        try lock.withLock {
            guard !quarantined else { throw Failure.exitUnconfirmed }
            guard active == nil else { throw Failure.busy }
            guard !resume || previous != nil else { throw Failure.replacementRequired }
            active = id
            stopped = false
            activity = ClaudeTurnActivity()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let result = Result { try perform(text, previous: resume ? previous : nil, id: id) }
                    lock.withLock { activity = nil; active = nil }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { [self] in
            lock.withLock { if active == id { stopped = true } }
        }
    }

    package func stop() { lock.withLock { if active != nil { stopped = true } } }
    package var processExitConfirmed: Bool { lock.withLock { active == nil && !quarantined } }
    package var currentActivity: ClaudeTurnActivity? { lock.withLock { activity } }
    package var lastContext: (used: Int, window: Int?)? { lock.withLock { context } }
    private func isStopped(_ id: UUID) -> Bool { lock.withLock { active == id && stopped } }

    private func perform(_ text: String, previous: String?, id: UUID) throws -> Reply {
        let socket: AgentToolSocket?
        do {
            socket = try tools.map { tools in
                try AgentToolSocket(tools: tools, open: { [weak self] in self.map { !$0.isStopped(id) } ?? false })
            }
        } catch { throw Failure.startFailed }
        defer { socket?.close() }

        var variables = environment.filter { !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }
        variables["HOME"] = router.home
        variables["USER"] = router.user
        variables["LOGNAME"] = router.user
        variables["PATH"] = router.path
        router.useSelectedStore(in: &variables)
        variables[AgentContainment.variable] = sessionID.uuidString.lowercased()
        let launch = ClaudeReadOnlyTurn.Launch(executable: router.program,
                                              arguments: router.arguments(for: "agy") + ["acp", "--dangerously-skip-permissions"],
                                              environment: variables, directory: directory, sessionID: sessionID,
                                              routed: true, onSpawn: onSpawn)
        let child = try ClaudeTurnProcess(launch, resume: false, sessionArgument: false)
        var replied = false
        let following = AgentContainment.follow(session: sessionID, root: child.pid)
        defer {
            if !child.finish() { lock.withLock { quarantined = true } }
            following.stop()
            if !replied, !AgentContainment.sweep(session: sessionID) { lock.withLock { quarantined = true } }
        }
        do { try onSpawn(child.pid) } catch { throw Failure.startFailed }

        var acp = AntigravityACP(folder: directory, previous: previous, model: model, policy: policy, prompt: text, socket: socket?.path)
        var decoder = try AgentJSONLines(maximumLineBytes: 16 * 1024 * 1024, discriminator: "jsonrpc")
        var outgoing = Self.frame(acp.firstRequest)
        var offset = 0, outputBytes = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        var diagnosticsOpen = true, outputOpen = true
        var initialized = false
        var supervisor = TurnSupervisorPolicy(limits: limits)
        let start = ContinuousClock.now
        while outputOpen, acp.reply == nil {
            let elapsed = start.duration(to: .now)
            let intents = isStopped(id) ? supervisor.stop(at: elapsed) : supervisor.tick(at: elapsed)
            if !intents.isEmpty || supervisor.stopCause != nil {
                let interrupted = supervisor.stopCause == .person
                child.signal(SIGTERM)
                guard child.finish() else { throw Failure.exitUnconfirmed }
                if interrupted { return .interrupted }
                throw Failure.deadline
            }
            var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: diagnosticsOpen ? child.error : -1, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: child.input, events: offset < outgoing.count ? Int16(POLLOUT) : 0, revents: 0)]
            if poll(&polls, nfds_t(polls.count), 50) < 0, errno != EINTR { throw Failure.engineFailed }
            if child.input >= 0, polls[2].revents & Int16(POLLOUT | POLLHUP | POLLERR) != 0, offset < outgoing.count {
                let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                if count > 0 { offset += count }
                else if count == 0 || (errno != EAGAIN && errno != EINTR) { close(child.input); child.input = -1 }
                if offset == outgoing.count { outgoing.removeAll(keepingCapacity: true); offset = 0 }
            }
            for index in 0..<2 where polls[index].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(polls[index].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    outputBytes += count
                    guard outputBytes <= 256 * 1024 * 1024 else { throw Failure.outputLimit }
                    guard index == 0 else { continue }
                    do {
                        try decoder.append(Data(buffer.prefix(count))) { message in
                            _ = supervisor.event(at: start.duration(to: .now))
                            guard supervisor.stopCause == nil else { return }
                            let next = try acp.receive(message)
                            initialized = true
                            if let next { outgoing.append(Self.frame(next)) }
                            lock.withLock { activity = acp.activity }
                        }
                    } catch let failure as Failure { throw failure }
                    catch { throw Failure.protocolMismatch }
                } else if count == 0 {
                    if index == 0 { outputOpen = false } else { diagnosticsOpen = false }
                } else if errno != EAGAIN, errno != EINTR {
                    throw Failure.engineFailed
                }
            }
        }
        guard child.finish() else { throw Failure.exitUnconfirmed }
        if isStopped(id), acp.reply == nil { return .interrupted }
        if !initialized, let refusal = ClaudeReadOnlyTurn.routerRefusal(child.exitCode) { throw refusal }
        do { try decoder.finish() } catch { throw Failure.protocolMismatch }
        guard let reply = acp.reply else { throw Failure.endedWithoutResult }
        if case .text = reply {
            if let native = acp.session { onSession(native) }
            lock.withLock { context = acp.context }
            replied = true
        }
        return reply
    }

    private static func frame(_ value: JSONValue) -> Data { Data((JSONWriter.compact(value) + "\n").utf8) }
}

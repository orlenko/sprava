import Brains
import Foundation

/// All effective local checks precede a person/binder turn. The only initial model request when the
/// person presses Enable is a fixed data-free canary, through the same launch and framing contract.
enum ClaudeNativeConversation {
    /// The limits of a turn that has tools: silence a little longer than the longest command, and a day in all.
    static func workingLimits() throws -> TurnSupervisorLimits {
        try .init(inactivity: .seconds(ClaudeReadLaunch.commandSeconds.most + 600), overall: .seconds(24 * 60 * 60), terminationGrace: .seconds(2))
    }

    /// `binder` gives the session its tools inside that folder; nil keeps it tool-free. With the router as the
    /// credential, `program` is the router: it picks the account and finds the CLI, so neither the CLI's signature
    /// nor its sign-in is checked here (decisions.md D61).
    static func driver(program: URL, support: URL, credential: ClaudeLaunchCredential, connection: UUID, session: UUID,
                       policy: String, binder: URL?, appTools: ClaudeAppTools?, model: ClaudeReadLaunch.Model = .opus,
                       environment: @escaping @Sendable () -> [String: String] = { PersonEnvironment.shared.forCommands() },
                       setup: @escaping @Sendable (URL) -> ClaudeReadLaunch.Setup? = { PersonClaudeSetup.launch(binder: $0) },
                       onSpawn: @escaping @Sendable (Int32) throws -> Void) async throws -> ClaudeConversationRuntime.Driver {
        let proxy = try binder.map { _ in try AgentEgressProxy.shared() }
        // A binder's commands run with what the person's shell exports (decisions.md D50). Asking the shell can take
        // as long as their profile does, so it is not done on a thread the other conversations need.
        // The router is looked for and looks for the CLI along the person's path, so a routed session asks too.
        let variables: [String: String] = binder == nil && credential.token != nil ? [:] : await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: environment()) }
        }
        let router: ClaudeReadLaunch.Router? = if case .router(let next) = credential {
            ClaudeAccountRouter.launch(program: program, next: next, variables: variables)
        } else if case .automatic(let route) = credential {
            ClaudeAccountRouter.launch(program: program, next: false, variables: variables, route: route)
        } else { nil }
        // What the person keeps for their own Claude Code sessions, and for this folder, goes with a binder's session
        // (decisions.md D57).
        let reach = binder.flatMap { folder in proxy.map { ClaudeReadLaunch.Reach(folder: folder, proxyPort: $0.port, variables: variables, setup: setup(folder)) } }
        // The turn's gate to the binder's sites may come before or after the agent starts; either way the proxy gets it.
        final class Sites: @unchecked Sendable { let lock = NSLock(); var pid: Int32?; var gate: AgentSiteGate? }
        let sites = Sites()
        let prepared = try ClaudeReadLaunch.prepare(program: program, support: support, connectionID: connection, sessionID: session,
                                                   credential: credential.token ?? "", policy: policy, reach: reach, appTools: appTools, model: model,
                                                   router: router, onSpawn: { pid in
            // sandbox-exec becomes the CLI, keeping this pid, and so does the router.
            sites.lock.withLock { sites.pid = pid; proxy?.authorize(pid, session: session, gate: sites.gate) }
            try onSpawn(pid)
        })
        // The sign-in Sprava checks is its own token's. A routed session's is the router's to find; one that is
        // not signed in fails its first turn with the CLI's own refusal.
        if !prepared.routed { try await ClaudeReadAccount.verify(prepared) }
        // A session with tools works as long as a terminal session would (decisions.md D52): the person stops a turn
        // that should end. Nothing arrives from the CLI while one command runs, so the silence allowed is longer than
        // the longest command; the limit on the whole turn is a day, there only so a turn nobody watches ends at all.
        let runner = ClaudeReadOnlyTurn(launch: prepared.launch,
            limits: try binder == nil && appTools == nil ? .init(inactivity: .seconds(90), overall: .seconds(240), terminationGrace: .seconds(2))
                                      : Self.workingLimits())
        return .init(run: { line, resume in
            switch try await runner.run(line, resume: resume) {
            case .text(let text): return text
            case .interrupted: return nil
            }
        }, stop: { runner.stop() }, exited: {
            // An agent that has ended is let nothing more through the proxy, which other binders' agents still use.
            let exited = runner.processExitConfirmed
            if exited, let pid = sites.lock.withLock({ sites.pid }) { proxy?.release(pid) }
            return exited
        }, hash: prepared.programHash, context: { runner.lastContext },
                     activity: { runner.currentActivity }, useSites: { gate in
            sites.lock.withLock { sites.gate = gate; if let pid = sites.pid { proxy?.use(gate, for: pid) } }
        }, searches: { runner.lastSearches }, ran: { runner.lastRan })
    }
}

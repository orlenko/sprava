import Brains
import Foundation

enum AntigravityNativeConversation {
    static func driver(program: URL, route: AssistantRoute, session: UUID, threads: CodexThreads, policy: String,
                       binder: URL, appTools: ClaudeAppTools?,
                       onSpawn: @escaping @Sendable (Int32) throws -> Void) async throws -> ClaudeConversationRuntime.Driver {
        let variables = await Task.detached(priority: .userInitiated) { PersonEnvironment.shared.forCommands() }.value
        let router = ClaudeAccountRouter.launch(program: program, next: false, variables: variables, route: route)
        let turn = AntigravityTurn(router: router, sessionID: session, previous: threads.thread(of: session), model: route.model,
                                   policy: policy, directory: binder, environment: variables, tools: appTools,
                                   limits: try ClaudeNativeConversation.workingLimits(), onSpawn: onSpawn,
                                   onSession: { threads.keep($0, for: session) })
        return .init(run: { line, resume in
            switch try await turn.run(line, resume: resume) {
            case .text(let text): return text
            case .interrupted: return nil
            }
        }, stop: { turn.stop() }, exited: { turn.processExitConfirmed }, hash: AssistantRoute.Provider.agy.sessionHash,
                     context: { turn.lastContext }, activity: { turn.currentActivity })
    }
}

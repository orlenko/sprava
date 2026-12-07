import Brains
import Foundation
import SpravaKit

/// The thread each Codex session of a binder continues (decisions.md D62). Claude takes the session id Sprava
/// gives it; Codex names a thread itself, so its id is kept here beside Sprava's session id: a small file of
/// Sprava's own, the newest few hundred. A session whose thread is not here cannot be continued, and starts
/// again from the saved conversation. The file holds two ids a row and nothing of a binder.
final class CodexThreads: @unchecked Sendable {
    static let most = 256
    private let file: URL
    private let lock = NSLock()
    init(support: URL, name: String = "codex-threads.json") { file = support.appendingPathComponent("brains").appendingPathComponent(name) }

    func thread(of session: UUID) -> String? { lock.withLock { load().last { $0.session == session }?.thread } }

    func keep(_ thread: String, for session: UUID) {
        guard CodexLaunch.isThread(thread) else { return }
        lock.withLock {
            let all = load().filter { $0.session != session } + [(session, thread)]
            let rows = all.suffix(Self.most).map { JSONValue.obj([("session", .str($0.session.uuidString)), ("thread", .str($0.thread))]) }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A thread that could not be written is one that cannot be continued; the conversation itself is saved elsewhere.
            try? AtomicFile.write(Data(JSONWriter.compact(.obj([("threads", .array(rows))])).utf8), to: file)
        }
    }

    private func load() -> [(session: UUID, thread: String)] {
        guard case .ok(let data) = SafeFile.read(file, limit: 256 * 1024), let parsed = try? JSONParser.parse(data), parsed.safety.isSafe else { return [] }
        return (parsed.value["threads"]?.arrayValue ?? []).compactMap { row in
            guard let session = row["session"]?.stringValue.flatMap(UUID.init(uuidString:)), let thread = row["thread"]?.stringValue, CodexLaunch.isThread(thread) else { return nil }
            return (session, thread)
        }
    }
}

/// A binder's session on Codex, as the runtime's driver (decisions.md D62): one run of the CLI a turn, through the
/// person's router, in the binder's folder.
enum CodexNativeConversation {
    /// What stands for the program in Sprava's record of a Codex session. It differs from a Claude session's, so a
    /// binder that changes from one to the other gets a new session, which starts from the saved conversation.
    static let hash = ClaudeReadLaunch.routerHash + "-codex"

    static func driver(program: URL, next: Bool, session: UUID, threads: CodexThreads, policy: String, binder: URL, appTools: ClaudeAppTools?,
                       route: AssistantRoute? = nil,
                       environment: @escaping @Sendable () -> [String: String] = { PersonEnvironment.shared.forCommands() },
                       onSpawn: @escaping @Sendable (Int32) throws -> Void) async throws -> ClaudeConversationRuntime.Driver {
        // A binder's commands run with what the person's shell exports (decisions.md D50), and the router is looked
        // for along the person's path. Asking the shell can take as long as their profile does.
        let variables: [String: String] = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: environment()) }
        }
        let router = ClaudeAccountRouter.launch(program: program, next: next, variables: variables, route: route)
        // The model is the one the person's Codex is set to; the router's accounts share that setting.
        let turn = try CodexTurn(router: router, sessionID: session, thread: threads.thread(of: session), policy: policy, folder: binder, variables: variables,
                                 appTools: appTools, limits: try ClaudeNativeConversation.workingLimits(), onSpawn: onSpawn,
                                 onThread: { threads.keep($0, for: session) })
        return .init(run: { line, resume in
            switch try await turn.run(line, resume: resume) {
            case .text(let text): return text
            case .interrupted: return nil
            }
        }, stop: { turn.stop() }, exited: { turn.processExitConfirmed }, hash: hash, context: { turn.lastContext },
                     activity: { turn.currentActivity }, searches: { turn.lastSearches }, ran: { turn.lastRan })
    }
}

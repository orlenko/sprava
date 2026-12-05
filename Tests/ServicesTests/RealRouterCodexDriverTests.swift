import Brains
import Darwin
import Foundation
@testable import Services
import SpravaKit
import Synchronization
import Testing

/// One real turn of a binder's Codex session as the runtime starts it (decisions.md D62): the driver the runtime
/// uses, with the person's shell asked for their path, Sprava's instructions for a Codex session as they are, and
/// a tool served as Sprava's tools are. It runs only when `SPRAVA_REAL_AIQ` names the router, spends a little of
/// whichever Codex account the router picks, on the model the person's Codex is set to, and removes the thread's
/// record afterwards. The binder is invented and holds two small files:
///
///     SPRAVA_REAL_AIQ=~/.local/bin/aiq ./scripts/test.sh --filter RealRouterCodexDriverTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"]?.isEmpty == false))
struct RealRouterCodexDriverTests {
    static func removeRecords(of thread: String) {
        let sessions = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        guard CodexLaunch.isThread(thread), let files = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in files where file.lastPathComponent.contains(thread) { try? FileManager.default.removeItem(at: file) }
    }

    @Test func aBindersCodexSessionAnswersInTheFormSpravaReadsAndUsesItsTools() async throws {
        let program = URL(fileURLWithPath: ((ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"] ?? "") as NSString).expandingTildeInPath)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("real-codex-driver-\(UUID().uuidString.prefix(8))")
        let binder = root.appendingPathComponent("workshop-example")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        try Data("# How this person works here\n\nAn invented binder for a check of the app. It holds no data.\n".utf8).write(to: binder.appendingPathComponent("AGENTS.md"))
        try Data("# Dashboard\n\n## To-dos\n\n- Tune the invented cello\n\n## Notes\n\nNothing yet.\n".utf8).write(to: binder.appendingPathComponent("DASHBOARD.md"))
        let threads = CodexThreads(support: root.appendingPathComponent("support")), session = UUID()
        defer {
            if let thread = threads.thread(of: session) { Self.removeRecords(of: thread) }
            try? FileManager.default.removeItem(at: root)
        }
        let calls = Mutex(0)
        let tools = ClaudeAppTools(tools: [.init(name: "list_todos", description: "Lists this binder's open to-dos.", schema: .obj([("type", .str("object")), ("properties", .obj([]))]))]) { _, _ in
            calls.withLock { $0 += 1 }
            return .init(content: .obj([("todos", .array([.obj([("id", .str("t1")), ("title", .str("Tune the invented cello"))])]))]))
        }
        let driver = try await CodexNativeConversation.driver(program: program, next: false, session: session, threads: threads,
                                                             policy: ClaudeConversationPolicy.codexSession(todos: true), binder: binder, appTools: tools, onSpawn: { _ in })
        let line = ClaudeConversationPolicy.message("This is a check of the app. List the to-dos with your to-do tool and tell me the title of the one there is.", revision: "invented", history: [])
        let reply = try #require(try await driver.run(line, false))
        // The reply is the one object Sprava asks for, and what it says came from the tool.
        let normalized = try #require(try JSONParser.parse(ClaudeBinderReply.normalize(reply, sources: [])).value.objectValue)
        let answer = try #require(normalized["answer"]?.stringValue)
        #expect(answer.lowercased().contains("cello") && !answer.contains(#"{"answer""#) && calls.withLock { $0 } >= 1)
        #expect(driver.exited() && threads.thread(of: session) != nil && driver.activity() == nil)
    }
}

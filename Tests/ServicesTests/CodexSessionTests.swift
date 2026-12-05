import Brains
import Darwin
import Foundation
@testable import Services
import SpravaKit
import Testing

/// A binder's session on Codex in the runtime (decisions.md D62): chosen by the message, started by the router,
/// kept apart from the binder's Claude session. Invented programs and replies only; nothing here starts a router.
@Suite struct CodexSessionTests {
    typealias Fixture = ClaudeConversationTests.Fixture

    /// A file that can be run, standing for the router: the fixture's engine answers in its place.
    func router(_ f: Fixture) async throws -> String {
        let file = f.root.appendingPathComponent("aiq")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        _ = try await f.runtime.handle(.init([(key: "command", value: .str("claude_router_set")), (key: "program", value: .str(file.path))]))
        return file.path
    }
    func send(_ f: Fixture, _ text: String, model: String?) async throws -> JSONObject {
        let id = UUID()
        _ = try await f.request("chat_send", [("request_id", .str(id.uuidString)), ("text", .str(text))] + (model.map { [("model", .str($0))] } ?? []))
        return try await f.completed(id)
    }
    func launches(_ f: Fixture) -> (sessions: [UUID], resumes: [Bool], policies: [String], credentials: [String], programs: [String], lines: [String]) {
        f.engine.lock.withLock { (f.engine.sessions, f.engine.resumes, f.engine.policies, f.engine.credentials, f.engine.programs, f.engine.lines) }
    }

    @Test func aMessageThatNamesCodexRunsThereInASessionOfItsOwn() async throws {
        let f = try Fixture(); try await f.connect()
        let program = try await router(f)
        #expect(try await send(f, "First, to Claude.", model: "opus")["phase"] == .str("replied"))
        let claude = try #require(launches(f).sessions.last)
        #expect(launches(f).policies.last?.contains("You are this binder's Claude") == true)

        #expect(try await send(f, "Now to Codex.", model: "codex")["phase"] == .str("replied"))
        var now = launches(f)
        let codex = try #require(now.sessions.last)
        // A new session, started by the router, with Codex's instructions and Sprava's tools.
        #expect(codex != claude && now.resumes.last == false && now.credentials.last == "router" && now.programs.last == program)
        #expect(now.policies.last?.contains("running as Codex") == true && now.policies.last?.contains("You are this binder's Claude") == false)
        #expect(f.engine.lock.withLock { f.engine.appTools?.tools.contains { $0.name == "browser_open" } } == true)
        // It starts from the saved conversation: the line carries what was said to Claude.
        #expect(now.lines.last?.contains("First, to Claude.") == true && now.lines.last?.hasSuffix("Now to Codex.") == true)
        // The instructions are Sprava's fixed words: nothing of the person's goes in an argument.
        #expect(now.policies.last?.contains("the person's instructions") == false)

        // The next message to Codex continues that session, and tells it nothing twice.
        #expect(try await send(f, "Again to Codex.", model: "codex")["phase"] == .str("replied"))
        now = launches(f)
        #expect(now.sessions.last == codex && now.resumes.last == true && now.lines.last?.contains("First, to Claude.") == false)

        // A message that names no model, as the remote page's do, stays with the Codex session that is there.
        #expect(try await send(f, "From the phone.", model: nil)["phase"] == .str("replied"))
        now = launches(f)
        #expect(now.sessions.last == codex && now.resumes.last == true && now.policies.last?.contains("running as Codex") == true)

        // Back to Claude: a new session again, told what was said meanwhile.
        #expect(try await send(f, "Back to Claude.", model: "sonnet")["phase"] == .str("replied"))
        now = launches(f)
        #expect(now.sessions.last != codex && now.sessions.last != claude && now.resumes.last == false && now.lines.last?.contains("Again to Codex.") == true)
        #expect(try await f.request("chat_history")["turns"]?.arrayValue?.count == 5)
        // With a Claude session there, a message that names no model is Opus, as before.
        #expect(try await send(f, "No model named.", model: nil)["phase"] == .str("replied"))
        let id = try #require(try ClaudeReadConnections(at: f.root.appendingPathComponent("support/brains/read-scopes.sqlite")).savedID(for: f.folder))
        #expect(f.runtime.models.choice(for: id) == .claude(.opus) && launches(f).policies.last?.contains("You are this binder's Claude") == true)
    }

    @Test func codexIsRefusedInWordsWhenItCannotStart() async throws {
        // Without the router there is nothing to start Codex with.
        let f = try Fixture(); try await f.connect()
        let refused = try #require(try JSONParser.parse(await f.runtime.respond(JSONWriter.compact(.obj([
            ("command", .str("chat_send")), ("binder", .str(f.folder.path)), ("request_id", .str(UUID().uuidString)), ("text", .str("To Codex.")), ("model", .str("codex"))])))).value.objectValue)
        #expect(refused["ok"] == .bool(false) && refused["code"] == .str("codex_needs_router") && refused["error"]?.stringValue?.contains("aiq") == true)
        // No turn was made, and the binder's choice is as it was.
        #expect(try await f.request("chat_history")["turns"]?.arrayValue?.isEmpty == true)
        let id = try #require(try ClaudeReadConnections(at: f.root.appendingPathComponent("support/brains/read-scopes.sqlite")).savedID(for: f.folder))
        #expect(f.runtime.models.choice(for: id) == .claude(.opus))

        // A binder connected without file changes has no tools, and Codex has no session without them.
        let plain = try Fixture(); try await plain.connect(files: false)
        _ = try await router(plain)
        await #expect(throws: ClaudeConversationRuntime.Refused.codexNeedsFiles) { _ = try await send(plain, "To Codex.", model: "codex") }
        #expect(try await send(plain, "To Claude.", model: nil)["phase"] == .str("replied"))
    }

    @Test func aLimitOnCodexAsksTheRouterForAnotherAccount() async throws {
        let f = try Fixture(); try await f.connect()
        _ = try await router(f)
        #expect(try await send(f, "To Codex.", model: "codex")["phase"] == .str("replied"))
        let session = try #require(launches(f).sessions.last)
        let polls = f.engine.lock.withLock { f.engine.polls }
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.usageLimit] }
        #expect(try await send(f, "Again.", model: "codex")["phase"] == .str("replied"))
        let now = launches(f)
        // The same Codex session, continued on the account the router gives next, after it read its accounts' quota.
        #expect(Array(now.credentials.suffix(2)) == ["router", "router-next"] && Array(now.sessions.suffix(2)) == [session, session])
        #expect(Array(now.resumes.suffix(2)) == [true, true] && now.policies.last?.contains("running as Codex") == true)
        #expect(f.engine.lock.withLock { f.engine.polls } == polls + 1)
    }

    @Test func aMessageThatNamesNoModelGoesToClaudeOnceTheRouterIsOff() async throws {
        let f = try Fixture(); try await f.connect()
        _ = try await router(f)
        #expect(try await send(f, "To Codex.", model: "codex")["phase"] == .str("replied"))
        _ = try await f.runtime.handle(.init([(key: "command", value: .str("claude_router_set")), (key: "program", value: .str(""))]))
        // The Codex session cannot be started any more: the message is not held back for it.
        #expect(try await send(f, "From the phone.", model: nil)["phase"] == .str("replied"))
        let now = launches(f)
        #expect(now.credentials.last == "invented-token" && now.resumes.last == false && now.policies.last?.contains("You are this binder's Claude") == true)
    }

    @Test func aFailedCodexTurnSaysItRanOnCodex() async throws {
        let f = try Fixture(); try await f.connect()
        _ = try await router(f)
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.routerNoQuota] }
        let codex = try await send(f, "To Codex.", model: "codex")
        #expect(codex["phase"] == .str("failed") && codex["reason"] == .str("no_quota") && codex["engine"] == .str("codex"))
        // A Claude turn's failure names no engine, as before.
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.routerNoQuota] }
        let claude = try await send(f, "To Claude.", model: "opus")
        #expect(claude["phase"] == .str("failed") && claude["reason"] == .str("no_quota") && claude["engine"] == nil)
    }

    @Test func aMessageNamesCodexByOneWord() throws {
        #expect(try ClaudeModelChoices.named("codex") == .codex && (try ClaudeModelChoices.named("haiku")) == .claude(.haiku) && (try ClaudeModelChoices.named(nil)) == nil)
        for bad in ["Codex", "codex --yolo", "gpt-invented", ""] {
            #expect(throws: ClaudeConversationRuntime.Refused.invalidRequest) { _ = try ClaudeModelChoices.named(bad) }
        }
        let choices = ClaudeModelChoices(), id = UUID()
        choices.choose(.codex, for: id)
        // A launch of Claude for a binder on Codex (there is none today) would take the usual model.
        #expect(choices.choice(for: id) == .codex && choices.model(for: id) == .opus)
    }

    @Test func aSessionsThreadIsKeptAndTheNewestFewHundredStay() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-codex-threads-\(UUID())")
        defer { try? FileManager.default.removeItem(at: support) }
        let threads = CodexThreads(support: support), session = UUID()
        #expect(threads.thread(of: session) == nil)
        func thread(_ n: Int) -> String { String(format: "0a1b2c3d-1111-4222-8333-%012d", n) }
        threads.keep(thread(1), for: session)
        // Another object reads what the first wrote, as the runtime does after a restart.
        #expect(CodexThreads(support: support).thread(of: session) == thread(1))
        // A session's later thread replaces its earlier one; what is no thread's id is not kept.
        threads.keep(thread(2), for: session); threads.keep("--last", for: session)
        #expect(threads.thread(of: session) == thread(2))
        for n in 0..<CodexThreads.most { threads.keep(thread(100 + n), for: UUID()) }
        #expect(threads.thread(of: session) == nil)
        // A file that is damaged reads as no threads, and is written anew.
        try Data("not json".utf8).write(to: support.appendingPathComponent("brains/codex-threads.json"))
        #expect(threads.thread(of: session) == nil)
        threads.keep(thread(3), for: session)
        #expect(threads.thread(of: session) == thread(3))
        var status = stat()
        #expect(stat(support.appendingPathComponent("brains/codex-threads.json").path, &status) == 0 && status.st_mode & 0o777 == 0o600)
    }

    /// The driver the runtime runs a Codex session through, against an invented router: a script that writes down
    /// how it was started and prints what the CLI prints.
    @Test func theDriverKeepsTheThreadAndASecondTurnContinuesIt() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-driver-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("router"), thread = "0a1b2c3d-1111-4222-8333-444455556666"
        try Data("""
        #!/bin/sh
        printf '%s ' "$@" > "\(root.path)/args"
        /bin/cat > "\(root.path)/line"
        printf '%s\\n' '{"type":"thread.started","thread_id":"\(thread)"}' '{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"An invented reply."}}' '{"type":"turn.completed","usage":{"input_tokens":42}}'
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let threads = CodexThreads(support: root.appendingPathComponent("support")), session = UUID()
        func driver(next: Bool) async throws -> ClaudeConversationRuntime.Driver {
            try await CodexNativeConversation.driver(program: script, next: next, session: session, threads: threads, policy: "Invented instructions.", binder: root,
                                                     appTools: nil, environment: { ["PATH": "/usr/bin:/bin"] }, onSpawn: { _ in })
        }
        let first = try await driver(next: false)
        #expect(try await first.run("An invented line.", false) == "An invented reply." && first.exited() && first.hash == CodexNativeConversation.hash)
        #expect(first.context()?.used == 42 && threads.thread(of: session) == thread)
        #expect(try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).hasPrefix("run codex --mode interactive -- exec --json "))
        // The runtime makes a driver a turn: the second finds the thread the first one kept, and asks for another account.
        let second = try await driver(next: true)
        #expect(try await second.run("Again.", true) == "An invented reply.")
        #expect(try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).hasPrefix("run codex --mode interactive --next -- exec resume \(thread) --json "))
        #expect(try String(contentsOf: root.appendingPathComponent("line"), encoding: .utf8) == "Again.")
        // A session with no thread kept has nothing to continue: the runtime starts it again from the saved conversation.
        let lost = try await CodexNativeConversation.driver(program: script, next: false, session: UUID(), threads: threads, policy: "", binder: root,
                                                            appTools: nil, environment: { [:] }, onSpawn: { _ in })
        await #expect(throws: ClaudeReadOnlyTurn.Failure.replacementRequired) { _ = try await lost.run("Again.", true) }
    }
}

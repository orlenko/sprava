import Brains
import BinderStore
import CaptureTestSupport
import Foundation
import SpravaKit
import SpravaTestSupport
import Testing
@testable import Services

/// What a turn's commands leave running outlives the turn (plan section 8 row 11): the runtime says how much there is,
/// ends it on the person's word, and ends it whenever the session is given up. Invented sessions; the processes are a
/// count the test keeps, so nothing real is started or ended.
@Suite struct ClaudeBackgroundWorkTests {
    final class Left: @unchecked Sendable {
        let lock = NSLock()
        var running: [UUID: Int] = [:], ended: [UUID] = [], sessions: [UUID] = []
        func set(_ count: Int, for id: UUID) { lock.withLock { running[id] = count } }
        var endedNow: [UUID] { lock.withLock { ended } }
    }
    struct Fixture {
        let s: PSetup, runtime: ClaudeConversationRuntime, engine: ClaudeConversationTests.Engine, left: Left
        init(_ s: PSetup? = nil, left: Left = Left(), configure: Bool = true) async throws {
            let s = try s ?? pSetup(); self.s = s; self.left = left
            let engine = ClaudeConversationTests.Engine(); self.engine = engine
            runtime = try ClaudeConversationRuntime(support: s.support, secrets: .init(read: { engine.lock.withLock { engine.token } }, replace: { token in engine.lock.withLock { engine.token = token } }),
                running: { id in left.lock.withLock { left.running[id] ?? 0 } },
                endRunning: { id in left.lock.withLock { left.ended.append(id); left.running[id] = nil }; return true },
                makeDriver: { _, _, _, session, policy, reach, appTools, _ in
                    if reach != nil { left.lock.withLock { left.sessions.append(session) } }
                    engine.lock.withLock { engine.reaches.append(reach); engine.appTools = appTools }
                    return engine.driver(policy: policy, session: session)
                }, context: { _, _, _, _, _ in .init(data: .obj([]), sources: []) })
            runtime.todoWriter.attach(commands: s.commands, queue: DispatchQueue(label: "invented-writer"))
            guard configure else { return }
            _ = try await runtime.handle(.init([(key: "command", value: .str("claude_configure")), (key: "program", value: .str("/invented/claude")), (key: "credential", value: .str("invented-token"))]))
            _ = try await request("claude_enable", [("documents", .bool(true)), ("intake", .bool(true)), ("files", .bool(true))])
        }
        func request(_ command: String, _ fields: [(String, JSONValue)] = []) async throws -> JSONObject {
            try await runtime.handle(.init([(key: "command", value: .str(command)), (key: "binder", value: .str(s.folder.path))] + fields.map { (key: $0.0, value: $0.1) }))
        }
        /// One finished turn; the native session it ran in.
        func turn() async throws -> UUID {
            let id = UUID()
            _ = try await request("chat_send", [("request_id", .str(id.uuidString)), ("text", .str("Invented request"))])
            for _ in 0..<400 {
                let r = try await request("chat_poll", [("request_id", .str(id.uuidString))])
                if !["accepted", "running"].contains(r["phase"]?.stringValue ?? "") { return try #require(left.lock.withLock { left.sessions.last }) }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ClaudeConversationRuntime.Refused.unavailable
        }
    }

    @Test func whatATurnLeftRunningIsCountedAndEndedOnThePersonsWord() async throws {
        let f = try await Fixture()
        // Before any turn there is no session, and nothing to stop.
        #expect(try await f.request("chat_background")["running"] == .int(0))
        #expect(try await f.request("chat_background_stop")["stopped"] == .int(0))
        let session = try await f.turn()
        // A turn that replied keeps its session, and ends nothing.
        #expect(!f.left.endedNow.contains(session))
        #expect(try await f.request("chat_background")["running"] == .int(0))
        f.left.set(2, for: session)
        #expect(try await f.request("chat_background")["running"] == .int(2))
        // The next turn runs in the same session, beside what was left.
        #expect(try await f.turn() == session && !f.left.endedNow.contains(session))
        #expect(try await f.request("chat_background_stop")["stopped"] == .int(2))
        #expect(f.left.endedNow.contains(session))
        #expect(try await f.request("chat_background")["running"] == .int(0))
        #expect(ClaudeConversationRuntime.commands.isSuperset(of: ["chat_background", "chat_background_stop"]))
    }

    @Test func clearingTheConversationEndsWhatItsSessionLeftRunning() async throws {
        let f = try await Fixture()
        let session = try await f.turn()
        f.left.set(1, for: session)
        _ = try await f.request("chat_clear")
        #expect(f.left.endedNow.contains(session))
        #expect(try await f.request("chat_background")["running"] == .int(0))
    }

    /// A runtime that starts again (the app was updated, the Mac restarted) finds a session with no turn in flight
    /// and leaves its work running, as it would have had the runtime stayed up.
    @Test func aRuntimeStartingAgainLeavesEarlierTurnsWorkRunning() async throws {
        let first = try await Fixture()
        let session = try await first.turn()
        let left = Left(); left.set(3, for: session)
        let next = try await Fixture(first.s, left: left, configure: false)
        #expect(try await next.request("chat_background")["running"] == .int(3))
        #expect(!left.endedNow.contains(session))
    }

    @Test func theStoreEndsEverySessionItGivesUp() throws {
        let s = try pSetup()
        let ended = Left()
        let state = try ClaudeConversationState(at: s.support.appendingPathComponent("runtime/invented-state.sqlite"), ending: { id in ended.lock.withLock { ended.ended.append(id) } })
        let binder = UUID(), generation = UUID()
        let one = try state.session(connection: binder, generation: generation, hash: "invented-a")
        // The same binder, generation and account: the same session, nothing ended; so too a turn that kept it.
        #expect(try state.session(connection: binder, generation: generation, hash: "invented-a").native == one.native)
        try state.exited(one, keep: true)
        let kept = try state.current(connection: binder)?.native
        #expect(ended.endedNow.isEmpty && kept == one.native)
        // Another account replaces it.
        let two = try state.session(connection: binder, generation: generation, hash: "invented-b")
        #expect(two.native != one.native && ended.endedNow == [one.native])
        // A session dropped after a turn that failed or was stopped.
        try state.exited(two, keep: false)
        let dropped = try state.current(connection: binder)
        #expect(ended.endedNow == [one.native, two.native] && dropped == nil)
        // A binder forgotten: disconnected, cleared, turned off.
        let three = try state.session(connection: binder, generation: generation, hash: "invented-b")
        try state.forget(connection: binder)
        #expect(ended.endedNow == [one.native, two.native, three.native])
        try state.forget(connection: binder)
        #expect(ended.endedNow.count == 3)
    }

    @Test func theSessionIsToldHowToLeaveWorkRunning() {
        let rule = ClaudeConversationPolicy.toolRule
        #expect(rule.contains("A command still running when you reply is not ended") && rule.contains("nohup") && rule.contains("say in your reply what you left running"))
    }
}

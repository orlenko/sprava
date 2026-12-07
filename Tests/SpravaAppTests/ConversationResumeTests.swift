import Foundation
import Services
import SpravaKit
@testable import SpravaApp
import Testing

@MainActor @Suite struct ConversationResumeTests {
    @MainActor final class Server {
        let scope = UUID(), request = UUID(), turn = UUID()
        var hasTurn = true
        var laterTurn: JSONValue?
        var phase = "running"
        var wrongScope = false
        var calls: [JSONObject] = []
        var polls = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
        var hold = true
        var activity: [(String, JSONValue)] = []
        let text = "Keep this exact invented question."

        func finish(_ phase: String) {
            self.phase = phase; hold = false
            let pending = waiting; waiting = []; pending.forEach { $0.resume() }
        }
        func answer(_ text: String) async throws -> String {
            let value = try JSONParser.parse(text).value
            calls.append(try #require(value.objectValue))
            let reply = JSONWriter.compact(.obj([("answer", .str("The saved invented answer.")), ("citations", .array([])), ("task", .null), ("draft", .null)]))
            var record: [(String, JSONValue)] = [("binder_id", .str(wrongScope ? "different-binder" : scope.uuidString)),
                ("request_id", .str(request.uuidString)), ("turn_id", .str(turn.uuidString)), ("text", .str(self.text)), ("phase", .str(phase))]
            switch value["command"]?.stringValue {
            case "claude_binder": return JSONWriter.compact(.obj([("ok", .bool(true)), ("enabled", .bool(true)), ("binder_id", .str(scope.uuidString))]))
            case "chat_latest": return JSONWriter.compact(.obj([("ok", .bool(true)), ("request_id", laterTurn?["request_id"] ?? (hasTurn ? .str(request.uuidString) : .null))]))
            case "chat_history":
                if phase == "replied" { record.append(("reply", .str(reply))) }
                var turns: [JSONValue] = hasTurn ? [.obj(record)] : []
                if let laterTurn { turns.append(laterTurn) }
                return JSONWriter.compact(.obj([("ok", .bool(true)), ("turns", .array(turns))]))
            case "chat_poll":
                polls += 1
                if hold { await withCheckedContinuation { waiting.append($0) } }
                record.removeAll { $0.0 == "phase" }
                record += [("phase", .str(phase)), ("reply", .str(reply)), ("ok", .bool(true))] + activity
                return JSONWriter.compact(.obj(record))
            case "chat_stop": finish("interrupted"); return #"{"ok":true}"#
            // Asked when a binder is shown and when a turn ends: what earlier turns left running (decisions.md D56).
            case "chat_background": return #"{"ok":true,"running":0}"#
            default: Issue.record("A restored turn must never be sent again"); throw ChatCommandFailure.invalidRequest
            }
        }
    }

    let folder = URL(fileURLWithPath: "/invented/workshop")
    func until(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
    func model(_ server: Server) -> ClaudeBinderConversation {
        ClaudeBinderConversation(client: RuntimeClient(answer: { try await server.answer($0) }))
    }

    @Test func theLineShownWhileATurnRunsSaysWhatItIsDoing() async {
        #expect(ClaudeBinderConversation.activityLine(doing: nil, steps: 0, elapsed: .seconds(5)) == "Starting\u{2026}")
        #expect(ClaudeBinderConversation.activityLine(doing: "Searching the binder", steps: 1, elapsed: .seconds(59)) == "Searching the binder \u{00B7} 1 step")
        #expect(ClaudeBinderConversation.activityLine(doing: "Thinking", steps: 12, elapsed: .seconds(190)) == "Thinking \u{00B7} 12 steps \u{00B7} 3 min")
        let server = Server(), conversation = model(server)
        defer { server.finish("interrupted") }
        server.hold = false
        server.activity = [("activity", .str("Reading \u{201C}quote.pdf\u{201D}")), ("steps", .int(4))]
        await conversation.show(folder)
        let shown = { conversation.chat.entries.first { $0.speaker == .binder }?.activity }
        await until { shown() == "Reading \u{201C}quote.pdf\u{201D} \u{00B7} 4 steps" }
        #expect(shown() == "Reading \u{201C}quote.pdf\u{201D} \u{00B7} 4 steps")
        server.activity = [("activity", .str("Thinking")), ("steps", .int(5))]
        await until { shown() == "Thinking \u{00B7} 5 steps" }
        #expect(shown() == "Thinking \u{00B7} 5 steps")
    }

    @Test func reopeningAnActiveConversationResumesTheReplyWithoutAcceptingAnotherTurn() async {
        let server = Server(), conversation = model(server)
        defer { server.finish("interrupted") }
        await conversation.show(folder); await until { server.polls == 1 }
        #expect(conversation.chat.isReplying)
        #expect(conversation.chat.entries.filter { $0.speaker == .person }.map(\.text) == [server.text])
        conversation.chat.draft = "A separate unsent follow-up"
        await conversation.show(folder)
        for _ in 0..<10 { await Task.yield() }
        #expect(server.polls == 1) // The first poll is held; another attachment would make two.
        server.finish("replied"); await until { !conversation.chat.isReplying }
        #expect(conversation.chat.entries.contains { $0.text == "The saved invented answer." && $0.state == .replied })
        #expect(conversation.chat.draft == "A separate unsent follow-up")
        #expect(server.calls.allSatisfy { $0["command"] != .str("chat_send") })
    }

    @Test(arguments: ["running", "replied"])
    func anOpenMacChatPicksUpTheWebPromptAndItsReply(phase: String) async {
        let server = Server(), conversation = model(server)
        defer { server.finish("interrupted") }
        server.hasTurn = false
        await conversation.show(folder)
        conversation.chat.draft = "Keep this unsent draft"
        await conversation.refreshRemoteTurn(in: folder)
        server.hasTurn = true
        server.phase = phase
        await conversation.refreshRemoteTurn(in: folder)
        if phase == "running" { await until { server.polls == 1 } }
        await conversation.refreshRemoteTurn(in: folder)
        #expect(conversation.chat.entries.map(\.id) == [server.request, server.turn])
        #expect(conversation.chat.entries.first?.text == server.text)
        #expect(conversation.chat.entries.last?.state == (phase == "running" ? .replying : .earlier))
        #expect(conversation.chat.draft == "Keep this unsent draft")
        #expect(server.calls.filter { $0["command"] == .str("chat_history") }.count == 2)
        #expect(server.polls == (phase == "running" ? 1 : 0))
    }

    @Test func aSecondWebExchangeFinishesWhileTheMacIsStillObservingTheFirst() async {
        let server = Server(), conversation = model(server)
        defer { server.finish("interrupted") }
        await conversation.show(folder)
        await until { server.polls == 1 }
        conversation.chat.draft = "Keep this separate draft"
        let request = UUID(), turn = UUID()
        server.laterTurn = .obj([("binder_id", .str(server.scope.uuidString)),
            ("request_id", .str(request.uuidString)), ("turn_id", .str(turn.uuidString)),
            ("text", .str("Second web question")), ("phase", .str("replied")),
            ("reply", .str(#"{"answer":"Second web answer"}"#))])
        await conversation.refreshRemoteTurn(in: folder)
        server.finish("replied")
        await until { !conversation.chat.isReplying }
        await conversation.refreshRemoteTurn(in: folder)
        await conversation.refreshRemoteTurn(in: folder)
        #expect(conversation.chat.entries.map(\.id) == [server.request, server.turn, request, turn])
        #expect(conversation.chat.entries.map(\.text) == [server.text, "The saved invented answer.", "Second web question", "Second web answer"])
        #expect(conversation.chat.draft == "Keep this separate draft")
        #expect(server.polls == 1 && server.calls.allSatisfy { $0["command"] != .str("chat_send") })
    }

    @Test func stopAfterReopeningNamesTheExistingRequestAndTurn() async throws {
        let server = Server(), conversation = model(server)
        defer { server.finish("interrupted") }
        await conversation.show(folder); await until { server.polls == 1 }
        await conversation.chat.stop(); await until { !conversation.chat.isReplying }
        let stop = try #require(server.calls.first { $0["command"] == .str("chat_stop") })
        #expect(stop["request_id"] == .str(server.request.uuidString) && stop["turn_id"] == .str(server.turn.uuidString))
        #expect(stop["binder"] == .str(folder.path))
        #expect(conversation.chat.entries.contains { $0.state == .stopped })
        #expect(server.calls.allSatisfy { $0["command"] != .str("chat_send") })
    }

    @Test func anotherBindersHistoryCannotStartPollingInThisConversation() async {
        let server = Server(); server.wrongScope = true
        let conversation = model(server)
        await conversation.show(folder)
        for _ in 0..<10 { await Task.yield() }
        #expect(server.polls == 0 && !conversation.chat.isReplying)
    }
}

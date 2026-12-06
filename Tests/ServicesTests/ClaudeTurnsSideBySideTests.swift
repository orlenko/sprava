import Foundation
import SpravaKit
import Testing
@testable import Services

/// A turn per binder at once (decisions.md D52; plan section 8, row 8). Binders are invented.
@Suite struct ClaudeTurnsSideBySideTests {
    typealias Fixture = ClaudeConversationTests.Fixture

    // One turn ran at a time for the whole app, and a message in another binder was answered "busy".
    @Test func aSecondBindersTurnRunsBesideTheFirstAndEachBinderStillHasOne() async throws {
        let f = try Fixture()
        try await f.connect()
        let garden = f.root.appendingPathComponent("garden")
        try AtomicFile.makePrivateFolder(garden)
        try Data(#"{"meta":{"name":"garden","schema_version":2},"open_items":[],"documents":[],"processing_log":[]}"#.utf8).write(to: garden.appendingPathComponent("catalog.json"))
        func other(_ command: String, _ fields: [(String, JSONValue)] = []) async throws -> JSONObject {
            try await f.runtime.handle(.init([(key: "command", value: .str(command)), (key: "binder", value: .str(garden.path))] + fields.map { (key: $0.0, value: $0.1) }))
        }
        _ = try await other("claude_enable", [("documents", .bool(true)), ("intake", .bool(true)), ("files", .bool(true))])

        f.engine.lock.withLock { f.engine.hold = true }
        let first = UUID(), second = UUID()
        _ = try await f.send(first, "Sort the invented workshop receipts.")
        for _ in 0..<200 where f.engine.lock.withLock({ f.engine.lines.count }) < 1 { try await Task.sleep(for: .milliseconds(10)) }
        // The other binder's message is taken while the first turn runs.
        _ = try await other("chat_send", [("request_id", .str(second.uuidString)), ("text", .str("List the invented seed orders."))])
        for _ in 0..<200 where f.engine.lock.withLock({ f.engine.lines.count }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.engine.lock.withLock { f.engine.lines.count } == 2)
        #expect(["accepted", "running"].contains(try await f.request("chat_poll", [("request_id", .str(first.uuidString))])["phase"]?.stringValue ?? ""))
        #expect(["accepted", "running"].contains(try await other("chat_poll", [("request_id", .str(second.uuidString))])["phase"]?.stringValue ?? ""))
        #expect(Set(f.engine.lock.withLock { f.engine.sessions }).count >= 2)
        // A binder still has one turn at a time.
        await #expect(throws: ClaudeConversationRuntime.Refused.busy) { _ = try await f.send(UUID(), "And the invoices.") }
        // The app is told so by a code, which is what a message queued behind a reply waits on.
        let refused = try #require(try JSONParser.parse(await f.runtime.respond(JSONWriter.compact(.obj([
            ("command", .str("chat_send")), ("binder", .str(f.folder.path)), ("request_id", .str(UUID().uuidString)), ("text", .str("And the invoices."))])))).value.objectValue)
        #expect(refused["ok"] == .bool(false) && refused["code"] == .str("busy"))

        f.engine.lock.withLock { f.engine.hold = false }
        #expect(try await f.completed(first)["phase"] == .str("replied"))
        var done: JSONObject?
        for _ in 0..<200 {
            let reply = try await other("chat_poll", [("request_id", .str(second.uuidString))])
            if !["accepted", "running"].contains(reply["phase"]?.stringValue ?? "") { done = reply; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(done?["phase"] == .str("replied"))
        // Each reply is in its own binder's conversation.
        #expect(done?["binder_id"] != (try await f.request("chat_poll", [("request_id", .str(first.uuidString))]))["binder_id"])
    }
}

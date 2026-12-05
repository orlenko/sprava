import Foundation
import Services
@testable import SpravaApp
import SpravaKit
import Testing

/// The switch in Settings that has the person's account router start Claude (decisions.md D61). A stand-in for
/// Sprava's background part answers; nothing here starts a router.
@MainActor
@Suite struct ClaudeRouterSwitchTests {
    /// The background part as the app sees it: whether a router is in use, and what the next change answers.
    final class Runtime: @unchecked Sendable {
        var router: String?, tokens = 0, refuse: String?, limited = false, asked: [String] = []
        func answer(_ text: String) throws -> String {
            let request = try JSONParser.parse(text).value
            if request["command"] == .str("claude_status") {
                return JSONWriter.compact(.obj([("ok", .bool(true)), ("enabled", .bool(router != nil || tokens > 0)), ("router", router.map(JSONValue.str) ?? .null),
                                                ("router_found", .str("/invented/bin/aiq")),
                                                ("tokens", .array((0..<tokens).map { .obj([("name", .str("invented-\($0)"))]) }))]))
            }
            if request["command"] == .str("claude_disconnect") { router = nil; tokens = 0; return #"{"ok":true}"# }
            guard request["command"] == .str("claude_router_set"), let program = request["program"]?.stringValue else { return #"{"ok":false,"error":"x"}"# }
            asked.append(program)
            if let refuse { return JSONWriter.compact(.obj([("ok", .bool(false)), ("code", .str(refuse)), ("error", .str("invented provider words"))])) }
            router = program.isEmpty ? nil : program
            return limited ? #"{"ok":true,"at_limit":true}"# : #"{"ok":true}"#
        }
    }

    @Test func aRouterFoundOnThisMacIsOfferedAndTurnedOnWithOneRequest() async throws {
        let runtime = Runtime()
        let model = ClaudeAccountModel(client: RuntimeClient(answer: { try runtime.answer($0) }), authenticate: {})
        await model.load()
        // Found, not in use: its path is in the field, and Claude is not set up.
        #expect(model.routerFound == "/invented/bin/aiq" && model.router == nil && model.routerPath == "/invented/bin/aiq" && !model.enabled)
        await model.useRouter()
        #expect(runtime.asked == ["/invented/bin/aiq"])
        #expect(model.router == "/invented/bin/aiq" && model.enabled && model.messagePlace == .router && model.messageKind == .done)
        // Turned off with no token of Sprava's own, Claude is not set up, and the page says what to do.
        await model.stopRouter()
        #expect(runtime.asked.last == "" && model.router == nil && !model.enabled && model.messagePlace == .setup)
    }

    @Test func withATokenSavedTurningTheRouterOffGoesBackToIt() async throws {
        let runtime = Runtime(); runtime.tokens = 1; runtime.limited = true
        let model = ClaudeAccountModel(client: RuntimeClient(answer: { try runtime.answer($0) }), authenticate: {})
        await model.load()
        model.routerPath = "  /invented/other/aiq \n"
        await model.useRouter()
        // Every account at its limit is said, and the router is in use all the same.
        #expect(runtime.asked == ["/invented/other/aiq"] && model.router == "/invented/other/aiq" && model.messageKind == .warning)
        #expect(model.message?.contains("usage limit") == true)
        await model.stopRouter()
        #expect(model.router == nil && model.enabled && model.message == "Sprava uses its own token again.")
    }

    @Test func disconnectingForgetsTheRouterAndOffersItAgain() async throws {
        let runtime = Runtime(); runtime.router = "/invented/bin/aiq"; runtime.tokens = 1
        let model = ClaudeAccountModel(client: RuntimeClient(answer: { try runtime.answer($0) }), authenticate: {})
        await model.load()
        #expect(model.router == "/invented/bin/aiq" && model.enabled)
        await model.disconnect()
        #expect(model.router == nil && !model.enabled && model.routerFound == "/invented/bin/aiq" && model.tokens.isEmpty)
    }

    @Test func aRefusalIsSaidInFixedWordsAndNothingChanges() async throws {
        let runtime = Runtime(); runtime.refuse = ClaudeSetupFailure.router.rawValue
        let model = ClaudeAccountModel(client: RuntimeClient(answer: { try runtime.answer($0) }), authenticate: {})
        await model.load()
        await model.useRouter()
        #expect(model.router == nil && model.message == ClaudeSetupFailure.router.message && model.messageKind == .failure)
        #expect(model.message?.contains("invented") == false)
        // A path that is not one is not sent.
        model.routerPath = "aiq"
        await model.useRouter()
        #expect(runtime.asked.count == 1 && model.messageKind == .warning)
        // A person who does not authorize the change changes nothing.
        struct Declined: Error {}
        let other = ClaudeAccountModel(client: RuntimeClient(answer: { try runtime.answer($0) }), authenticate: { throw Declined() })
        await other.load()
        await other.useRouter()
        #expect(runtime.asked.count == 1 && other.router == nil && other.messageKind == .failure)
    }
}

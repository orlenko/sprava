import Brains
import Foundation
@testable import Services
import SpravaKit
import Testing

@Suite struct AssistantRouteTests {
    static let claude = AssistantRoute(provider: .claude, account: "claude/invented", model: "opus", effort: nil, launchArguments: [])
    static let codex = AssistantRoute(provider: .codex, account: "codex/invented", model: "codex-invented", effort: nil, launchArguments: [])
    static let agy = AssistantRoute(provider: .agy, account: "agy/invented", model: "gemini-invented-high", effort: nil, launchArguments: [])

    @Test(arguments: [ClaudeReadOnlyTurn.Failure.authentication, .routerAccountUnavailable])
    func retriesAcrossProvidersAfterEarlyAccountFailure(_ failure: ClaudeReadOnlyTurn.Failure) async throws {
        let f = try ClaudeConversationTests.Fixture(selectRoute: { _, _, allowed, excluded in
            #expect(allowed == [.claude, .codex, .agy])
            if excluded.isEmpty { return Self.claude }
            #expect(excluded == [Self.claude.account])
            return Self.codex
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.connect()
        _ = try await CodexSessionTests().router(f)
        f.engine.lock.withLock { f.engine.failNext = [failure] }
        let result = try await CodexSessionTests().send(f, "Invented follow-up.", model: nil)
        #expect(result["phase"] == .str("replied"))
        let launches = CodexSessionTests().launches(f)
        #expect(Array(launches.credentials.suffix(2)) == ["claude", "codex"])
        #expect(Array(launches.resumes.suffix(2)) == [false, false])
        #expect(try await f.request("chat_history")["turns"]?.arrayValue?.count == 1)
    }

    @Test func continuesAntigravityAndSuppliesSavedHistoryWhenSwitching() async throws {
        let selection = RouteSelection()
        let f = try ClaudeConversationTests.Fixture(selectRoute: { _, _, _, _ in selection.route })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.connect()
        _ = try await CodexSessionTests().router(f)
        _ = try await CodexSessionTests().send(f, "First invented message.", model: nil)
        selection.route = Self.agy
        _ = try await CodexSessionTests().send(f, "Second invented message.", model: nil)
        let latest = CodexSessionTests().launches(f)
        #expect(latest.policies.last?.contains("running as Antigravity") == true)
        #expect(latest.lines.last?.contains("First invented message.") == true)
        #expect(latest.credentials.last == "agy")
        _ = try await CodexSessionTests().send(f, "Third invented message.", model: nil)
        #expect(CodexSessionTests().launches(f).resumes.last == true)
    }

    @Test func doesNotReplayAfterAuthenticationFailsFollowingATool() async throws {
        let f = try ClaudeConversationTests.Fixture(selectRoute: { _, _, _, excluded in
            #expect(excluded.isEmpty)
            return Self.codex
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.connect()
        _ = try await CodexSessionTests().router(f)
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.authenticationMidTurn] }
        let result = try await CodexSessionTests().send(f, "Invented prompt.", model: nil)
        #expect(result["phase"] == .str("failed"))
        #expect(result["reason"] == .str("authentication"))
        #expect(result["engine"] == .str("codex"))
        #expect(CodexSessionTests().launches(f).credentials.filter { $0 == "codex" }.count == 1)
    }

    @Test func readsAIQsRouteAndBindsTheAccountAsOneArgument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-route-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let router = root.appendingPathComponent("aiq")
        let script = #"""
        #!/bin/sh
        test "$#" -eq 5 && test "$1" = route && test "$2" = --supported && test "$3" = claude,codex,agy &&
          test "$4" = --exclude && test "$5" = claude/invented || exit 78
        printf '%s\n' '{"version":1,"provider":"codex","account":"codex/invented","model":"gpt-invented","effort":"high","scope":"sol"}'
        """#
        try script.write(to: router, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
        let route = try await AssistantRoute.select(program: router, folder: root, providers: AssistantRoute.Provider.allCases,
                                                    excluding: ["claude/invented"], environment: { [:] })
        #expect(route.launchArguments == ["run", "codex", "--mode", "interactive", "--account", "codex/invented",
                                          "--model-scope", "sol", "--"])
        #expect(route.model == "gpt-invented" && route.effort == "high")
    }

    @Test func distinguishesLoginAndQuotaFailuresFromAnInvalidResponse() throws {
        let providers = AssistantRoute.Provider.allCases
        #expect(throws: AssistantRoute.Failure.needsLogin) {
            try AssistantRoute.decode(Data(#"{"version":1,"error":"login-unavailable"}"#.utf8),
                                      status: 78, providers: providers, excluding: [])
        }
        #expect(throws: AssistantRoute.Failure.noQuota) {
            try AssistantRoute.decode(Data(#"{"version":1,"error":"pool-exhausted"}"#.utf8),
                                      status: 75, providers: providers, excluding: [])
        }
        #expect(throws: AssistantRoute.Failure.unavailable) {
            try AssistantRoute.decode(Data(#"{"version":1,"provider":"codex","account":"codex/invented","model":"--option"}"#.utf8),
                                      status: 0, providers: providers, excluding: ["codex/invented"])
        }
    }

    private final class RouteSelection: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = AssistantRouteTests.claude
        var route: AssistantRoute {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}

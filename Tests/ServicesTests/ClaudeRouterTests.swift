import Brains
import Darwin
import Foundation
@testable import Services
import SpravaKit
import Testing

/// The person's account router in the runtime (decisions.md D61): turned on after one check, it starts every Claude
/// launch, and Sprava names no account. Invented programs and replies only; nothing here starts a router.
@Suite struct ClaudeRouterTests {
    typealias Fixture = ClaudeConversationTests.Fixture

    /// A file that can be run, standing for the router: the fixture's engine answers in its place.
    func router(_ f: Fixture) throws -> String {
        let file = f.root.appendingPathComponent("aiq")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }
    func set(_ f: Fixture, _ program: String) async throws -> JSONObject {
        try await f.runtime.handle(.init([(key: "command", value: .str("claude_router_set")), (key: "program", value: .str(program))]))
    }
    func status(_ f: Fixture) async throws -> JSONObject { try await f.runtime.handle(.init([(key: "command", value: .str("claude_status"))])) }
    func last(_ f: Fixture, _ count: Int = 1) -> [String] { f.engine.lock.withLock { Array(f.engine.credentials.suffix(count)) } }

    @Test func theRouterTurnsOnAfterOneCheckAndTheBindersStayConnected() async throws {
        let f = try Fixture(); try await f.connect()
        let program = try router(f)
        #expect(try await status(f)["router"] == .null)
        #expect(try await set(f, program)["at_limit"] == nil)
        // One data-free check went through the router, and the binder is connected as it was.
        #expect(last(f) == ["router"] && f.engine.lock.withLock { f.engine.programs.last } == program)
        #expect(f.engine.lock.withLock { f.engine.lines.last } == "Read CURRENT_CHECK in the app's current policy and return only its exact value.")
        let now = try await status(f)
        #expect(now["enabled"] == .bool(true) && now["router"] == .str(program))
        #expect(try await f.request("claude_binder")["enabled"] == .bool(true))
        let id = UUID(); _ = try await f.send(id, "Hello"); #expect(try await f.completed(id)["phase"] == .str("replied"))
        #expect(last(f) == ["router"] && f.engine.lock.withLock { f.engine.programs.last } == program)
        // Turned off, Sprava's own token is used again, with the program it was checked with.
        _ = try await set(f, "")
        #expect(try await status(f)["router"] == .null)
        let next = UUID(); _ = try await f.send(next, "Again"); #expect(try await f.completed(next)["phase"] == .str("replied"))
        #expect(last(f) == ["invented-token"] && f.engine.lock.withLock { f.engine.programs.last } == "/invented/claude")
    }

    @Test func theRouterAloneSetsClaudeUp() async throws {
        let f = try Fixture()
        #expect(try await status(f)["enabled"] == .bool(false))
        _ = try await set(f, try router(f))
        let now = try await status(f)
        #expect(now["enabled"] == .bool(true) && now["tokens"] == .array([]))
        _ = try await f.request("claude_enable", [("documents", .bool(true)), ("intake", .bool(true)), ("files", .bool(true))])
        let id = UUID(); _ = try await f.send(id, "Hello"); #expect(try await f.completed(id)["phase"] == .str("replied"))
        #expect(last(f) == ["router"])
        // Turned off with no token of Sprava's own, Claude is not set up, and the binder says so when written to.
        _ = try await set(f, "")
        #expect(try await status(f)["enabled"] == .bool(false))
        await #expect(throws: ClaudeConversationRuntime.Refused.self) { try await f.send(UUID(), "Again") }
    }

    @Test func aLimitAsksTheRouterForAnotherAccount() async throws {
        let f = try Fixture(); try await f.connect()
        _ = try await set(f, try router(f))
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.usageLimit] }
        let id = UUID(); _ = try await f.send(id, "Which bylaw?")
        #expect(try await f.completed(id)["phase"] == .str("replied"))
        // The router was told to look at its accounts, then asked for another one.
        #expect(last(f, 2) == ["router", "router-next"] && f.engine.lock.withLock { f.engine.polls } == 1)

        // Three accounts at their limit end the turn; no account is named, since Sprava knows none.
        f.engine.lock.withLock { f.engine.failNext = Array(repeating: ClaudeReadOnlyTurn.Failure.usageLimit, count: 3) }
        let again = UUID(); _ = try await f.send(again, "Which bylaw?")
        let done = try await f.completed(again)
        #expect(done["phase"] == .str("failed") && done["reason"] == .str("usage_limit") && done["account"] == nil)
        #expect(last(f, 3) == ["router", "router-next", "router-next"] && f.engine.lock.withLock { f.engine.polls } == 3)
        // Nothing stays held, so the next turn runs.
        let next = UUID(); _ = try await f.send(next, "Again."); #expect(try await f.completed(next)["phase"] == .str("replied"))
    }

    /// With the router off, an account the person named like the router is still named when it meets its limit.
    @Test func anAccountNamedLikeTheRouterIsStillNamed() async throws {
        let f = try Fixture(); try await f.connect()
        #expect(!ClaudeAccountName.isValid(ClaudeAccountRouter.name))
        _ = try await f.runtime.handle(.init([(key: "command", value: .str("claude_token_save")), (key: "name", value: .str("router-work")), (key: "credential", value: .str("invented-second-token"))]))
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.usageLimit, ClaudeReadOnlyTurn.Failure.usageLimitMidTurn] }
        let id = UUID(); _ = try await f.send(id, "Tidy up.")
        let done = try await f.completed(id)
        #expect(done["phase"] == .str("failed") && done["reason"] == .str("usage_limit") && done["account"] == .str("router-work"))
    }

    @Test func noQuotaAndARouterThatStartsNothingAreSaid() async throws {
        let f = try Fixture(); try await f.connect()
        _ = try await set(f, try router(f))
        for (failure, reason) in [(ClaudeReadOnlyTurn.Failure.routerNoQuota, "no_quota"), (.routerRefused, "router_refused")] {
            f.engine.lock.withLock { f.engine.failNext = [failure] }
            let id = UUID(); _ = try await f.send(id, "Which bylaw?")
            let done = try await f.completed(id)
            #expect(done["phase"] == .str("failed") && done["reason"] == .str(reason) && done["account"] == nil)
        }
        #expect(f.engine.lock.withLock { f.engine.polls } == 0)
        let log = try String(contentsOf: f.root.appendingPathComponent("support/runtime/jobs.log"), encoding: .utf8)
        #expect(log.contains("reason=no_quota") && log.contains("reason=router_refused") && !log.contains(f.root.path))
    }

    @Test func aRouterThatCannotStartClaudeIsNotTurnedOn() async throws {
        let f = try Fixture(); try await f.connect()
        // Not a program at all.
        await #expect(throws: ClaudeSetupFailure.router) { try await set(f, f.root.appendingPathComponent("missing").path) }
        await #expect(throws: ClaudeConversationRuntime.Refused.self) { try await set(f, "relative/aiq") }
        // A router with nothing to start.
        let program = try router(f)
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.routerRefused] }
        await #expect(throws: ClaudeSetupFailure.router) { try await set(f, program) }
        #expect(try await status(f)["router"] == .null)
        // Every account at its limit still shows the router works.
        f.engine.lock.withLock { f.engine.failNext = [ClaudeReadOnlyTurn.Failure.routerNoQuota] }
        #expect(try await set(f, program)["at_limit"] == .bool(true))
        #expect(try await status(f)["router"] == .str(program))
    }

    /// A routed session without tools runs in a folder of Sprava's own, and the CLI keeps its record in the person's
    /// Claude Code folder under that folder's path. The record goes with the folder, and nothing else there does.
    @Test func theRecordOfARoutedSessionGoesWithItsFolder() async throws {
        let f = try Fixture(); try await f.connect(files: false)
        _ = try await set(f, try router(f))
        let connection = try #require(try await f.request("claude_binder")["binder_id"]?.stringValue)
        let session = UUID().uuidString
        let home = f.root.appendingPathComponent("support/brains/read-homes/\(connection)/\(session)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let projects = f.root.appendingPathComponent("person/.claude/projects")
        // The record's name as the CLI makes it: whole when the path is short, cut with letters of its own when long.
        // It names the folder as the kernel does, which is not always how the app spelled it (`/private/var`).
        let real = realpath(home.path, nil); defer { free(real) }
        let name = ClaudeReadLaunch.Router.recordName(of: URL(fileURLWithPath: try #require(real.map { String(cString: $0) })))
        let record = projects.appendingPathComponent(name.whole ? name.start : name.start + "rtyjdu")
        let own = projects.appendingPathComponent(ClaudeReadLaunch.Router.recordName(of: f.folder).start)
        for folder in [record, own] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: folder.appendingPathComponent("invented.jsonl"))
        }
        let id = UUID(); _ = try await f.send(id, "Hello"); #expect(try await f.completed(id)["phase"] == .str("replied"))
        #expect(!FileManager.default.fileExists(atPath: record.path) && !FileManager.default.fileExists(atPath: home.path))
        // The binder's own sessions, which the person's terminal made, stay.
        #expect(FileManager.default.fileExists(atPath: own.appendingPathComponent("invented.jsonl").path))
    }
}

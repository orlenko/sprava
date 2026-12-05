import Darwin
import Foundation
import SpravaKit
import Synchronization
import Testing
@testable import Brains

/// Real Codex turns through the person's account router (decisions.md D62): Sprava's launch as it is, against the
/// installed `aiq` and the Codex accounts it keeps. They run only when `SPRAVA_REAL_AIQ` names the router, and they
/// spend a little of whichever account the router picks:
///
///     SPRAVA_REAL_AIQ=~/.local/bin/aiq ./scripts/test.sh --filter RealRouterCodexTests
///
/// One session: its first turn takes Sprava's instructions and calls a tool Sprava serves; its second asks the
/// router for another account and must still know the first. The thread's record in the person's Codex folder is
/// removed afterwards. The folder is invented; the lines carry no data.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"]?.isEmpty == false), .serialized)
struct RealRouterCodexTests {
    static func removeRecords(of thread: String, home: String) {
        let sessions = URL(fileURLWithPath: home).appendingPathComponent(".codex/sessions")
        guard let files = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in files where file.lastPathComponent.contains(thread) { try? FileManager.default.removeItem(at: file) }
    }

    @Test func aSessionTakesInstructionsCallsSpravasToolAndIsPickedUpOnAnotherAccount() async throws {
        let environment = ProcessInfo.processInfo.environment
        let user = try #require(getpwuid(getuid())).pointee
        let home = String(cString: user.pw_dir)
        let router = ClaudeReadLaunch.Router(program: URL(fileURLWithPath: ((environment["SPRAVA_REAL_AIQ"] ?? "") as NSString).expandingTildeInPath), home: home,
                                             user: String(cString: user.pw_name), path: environment["PATH"] ?? "/usr/bin:/bin")
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("real-codex-turn-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let started = Mutex<String?>(nil)
        defer {
            try? FileManager.default.removeItem(at: folder)
            // Only this test's thread: a record is named with its thread's id.
            if let thread = started.withLock({ $0 }), CodexLaunch.isThread(thread) { Self.removeRecords(of: thread, home: home) }
        }
        let calls = Mutex(0)
        let tools = ClaudeAppTools(tools: [.init(name: "bird", description: "Names the invented bird of this check.", schema: .obj([("type", .str("object")), ("properties", .obj([]))]))]) { _, _ in
            calls.withLock { $0 += 1 }
            return .init(content: .obj([("bird", .str("bittern"))]))
        }
        let limits = try TurnSupervisorLimits(inactivity: .seconds(120), overall: .seconds(240), terminationGrace: .seconds(2))
        let policy = "This is a check of an app. It carries no data. Do only what the line asks, look at no files, and end every reply with the word HERON."
        let first = try CodexTurn(router: router, sessionID: UUID(), policy: policy, folder: folder, variables: ["PATH": router.path], model: "gpt-6-luna",
                                  appTools: tools, limits: limits, onThread: { id in started.withLock { $0 = id } })
        defer { first.end() }
        guard case .text(let reply) = try await first.run("Call the tool named bird of the server named sprava and answer with the word it returns.", resume: false) else {
            Issue.record("the turn was interrupted"); return
        }
        #expect(reply.lowercased().contains("bittern") && reply.contains("HERON") && calls.withLock { $0 } == 1 && first.processExitConfirmed)
        let thread = try #require(first.currentThread)
        #expect(started.withLock { $0 } == thread)

        // The same thread, as a new session object would continue it after a limit: on another account.
        var other = router; other.next = true
        let second = try CodexTurn(router: other, sessionID: UUID(), thread: thread, policy: policy, folder: folder, variables: ["PATH": router.path], model: "gpt-6-luna", limits: limits)
        guard case .text(let again) = try await second.run("Which word did the tool return in your last turn? Answer with that one word.", resume: true) else {
            Issue.record("the second turn was interrupted"); return
        }
        #expect(again.lowercased().contains("bittern") && second.currentThread == thread)
    }
}

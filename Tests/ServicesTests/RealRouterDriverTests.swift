import Brains
import Darwin
import Foundation
@testable import Services
import SpravaKit
import Testing

/// One real, data-free turn through the person's account router as the runtime starts it (decisions.md D61): the
/// driver the app uses, with the person's shell asked for their path, no check of the CLI's signature or sign-in,
/// and the fixed question Sprava asks before it turns the router on. It runs only when `SPRAVA_REAL_AIQ` names the
/// router, spends a little of whichever account the router picks, and removes the session's record afterwards:
///
///     SPRAVA_REAL_AIQ=~/.local/bin/aiq ./scripts/test.sh --filter RealRouterDriverTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"]?.isEmpty == false))
struct RealRouterDriverTests {
    @Test func theCheckSpravaMakesBeforeTurningTheRouterOnAnswers() async throws {
        let program = URL(fileURLWithPath: ((ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"] ?? "") as NSString).expandingTildeInPath)
        let mark = "real-router-driver-\(UUID().uuidString)"
        let support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(mark)
        try AtomicFile.makePrivateFolder(support)
        let connection = UUID(), session = UUID()
        let home = support.appendingPathComponent("brains/read-homes/\(connection.uuidString)/\(session.uuidString)")
        let router = ClaudeAccountRouter.launch(program: program, next: false, variables: [:])
        defer {
            // Only records this run named, as the kernel and as Foundation spell the folder.
            let real = realpath(home.path, nil); defer { free(real) }
            for folder in [home, real.map { URL(fileURLWithPath: String(cString: $0)) }].compactMap({ $0 }) {
                for record in router.records(of: folder) where record.lastPathComponent.contains(mark) { try? FileManager.default.removeItem(at: record) }
            }
            try? FileManager.default.removeItem(at: support)
        }
        let driver = try await ClaudeNativeConversation.driver(program: program, support: support, credential: .router(next: false), connection: connection, session: session,
                                                              policy: ClaudeConversationRuntime.setupPolicy + "\nCURRENT_CHECK=FIRST", binder: nil, appTools: nil, model: .haiku,
                                                              onSpawn: { _ in })
        #expect(driver.hash == ClaudeReadLaunch.routerHash)
        let answer = try await driver.run(ClaudeConversationRuntime.setupQuestion, false)
        #expect(answer?.trimmingCharacters(in: .whitespacesAndNewlines) == "FIRST")
        for _ in 0..<300 where !driver.exited() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(driver.exited())
        // The record is where the runtime looks to remove it with the session's folder.
        let real = realpath(home.path, nil); defer { free(real) }
        #expect(router.records(of: URL(fileURLWithPath: try #require(real.map { String(cString: $0) }))).count == 1)
    }
}

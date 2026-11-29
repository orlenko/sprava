import Darwin
import Foundation
import Testing
@testable import Brains

/// What a turn's commands still run when it replies is left running; a turn that fails ends it (plan section 8
/// row 11). Invented subprocesses in the session's own sandbox mark: no installed model, binder or network.
@Suite(.serialized) struct BackgroundWorkTests {
    private final class Fixture: Sendable {
        let directory: URL, session = UUID()
        let runner: ClaudeReadOnlyTurn
        init(_ mode: String) throws {
            directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("background-work-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("fake.py")
            try Self.script.write(to: script, atomically: true, encoding: .utf8)
            let locator = Process(), located = Pipe()
            locator.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            locator.arguments = ["--find", "python3"]; locator.standardOutput = located
            try locator.run()
            let python = String(decoding: located.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            locator.waitUntilExit()
            guard locator.terminationStatus == 0, python.hasPrefix("/") else { throw ClaudeReadOnlyTurn.Failure.startFailed }
            let profile = "(version 1)\n(allow default)\n" + AgentContainment.rule(session: session)
            runner = ClaudeReadOnlyTurn(launch: .init(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                arguments: ["-p", profile, python, "-I", "-S", "-u", script.path, mode], environment: [:], directory: directory, sessionID: session, tools: ["Bash"]),
                limits: try .init(inactivity: .seconds(10), overall: .seconds(20), terminationGrace: .milliseconds(100)))
        }
        deinit { AgentContainment.sweep(session: session); try? FileManager.default.removeItem(at: directory) }
        static let script = #"""
        import json, subprocess, sys
        mode, sid = sys.argv[1], sys.argv[-1]
        def emit(value):
            print(json.dumps(value), flush=True)
        emit(dict(type='system', subtype='init', session_id=sid, tools=['Bash'], mcp_servers=[], permissionMode='dontAsk'))
        line = json.loads(sys.stdin.readline())
        emit(dict(type='user', session_id=sid, message=dict(role='user', content=line['message']['content'])))
        # What a command leaves behind with `nohup ... &`: its own session, no stream of the turn's.
        subprocess.Popen(['/bin/sleep', '300'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        if mode == 'replies':
            emit(dict(type='result', session_id=sid, subtype='success', is_error=False, result='left one running'))
        sys.exit(0)
        """#
    }

    @Test func whatATurnLeftRunningOutlivesItsReplyAndIsEndedWhenAsked() async throws {
        let f = try Fixture("replies")
        #expect(try await f.runner.run("Start it", resume: false) == .text("left one running"))
        let left = AgentContainment.running(session: f.session)
        #expect(left.count == 1 && f.runner.processExitConfirmed)
        // Another session's mark finds none of it.
        #expect(AgentContainment.running(session: UUID()).isEmpty)
        #expect(AgentContainment.sweep(session: f.session) && AgentContainment.running(session: f.session).isEmpty)
        if let pid = left.first { #expect(kill(pid, 0) != 0) }
    }

    @Test func aTurnThatFailsEndsWhatItStarted() async throws {
        let f = try Fixture("fails")
        await #expect(throws: ClaudeReadOnlyTurn.Failure.endedWithoutResult) { _ = try await f.runner.run("Start it", resume: false) }
        #expect(AgentContainment.running(session: f.session).isEmpty)
    }
}

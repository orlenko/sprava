import Darwin
import Foundation
import Testing
@testable import Brains

/// Invented subprocesses only: no installed model, authentication, profile, binder or network.
@Suite(.serialized) struct ClaudeReadOnlyTurnTests {
    private final class Fixture: Sendable {
        let directory: URL
        let runner: ClaudeReadOnlyTurn
        init(_ mode: String, inactivity: Duration = .seconds(10), overall: Duration = .seconds(20),
             environment: [String: String] = [:], routed: Bool = false, onSpawn: @escaping @Sendable (pid_t) throws -> Void = { _ in }) throws {
            directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-turn-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("fake.py")
            try Self.script.write(to: script, atomically: true, encoding: .utf8)
            // /usr/bin/python3 is an xcrun shim that adds compiler variables. Test the interpreter itself.
            let locator = Process(), located = Pipe()
            locator.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            locator.arguments = ["--find", "python3"]; locator.standardOutput = located
            try locator.run()
            let path = String(decoding: located.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            locator.waitUntilExit()
            guard locator.terminationStatus == 0, path.hasPrefix("/") else { throw ClaudeReadOnlyTurn.Failure.startFailed }
            runner = ClaudeReadOnlyTurn(launch: .init(executable: URL(fileURLWithPath: path),
                arguments: ["-I", "-S", "-u", script.path, mode], environment: environment, directory: directory, sessionID: UUID(),
                tools: mode.hasPrefix("background") ? ["Bash", "TaskStop"] : [], routed: routed, onSpawn: onSpawn),
                limits: try .init(inactivity: inactivity, overall: overall, terminationGrace: .milliseconds(100)))
        }
        deinit { try? FileManager.default.removeItem(at: directory) }
        func ready() async throws -> pid_t {
            let file = directory.appendingPathComponent("ready")
            for _ in 0..<1000 {
                if let text = try? String(contentsOf: file, encoding: .utf8), let pid = Int32(text) { return pid }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ClaudeReadOnlyTurn.Failure.startFailed
        }
        static let script = #"""
        import json, os, signal, sys, time
        mode, sid = sys.argv[1], sys.argv[-1]
        def emit(value):
            print(json.dumps(value), flush=True)
        def result(text='invented reply', failed=False):
            emit(dict(type='result', session_id=sid, subtype='error_during_execution' if failed else 'success', is_error=failed, result=text))
        if mode == 'silent':
            time.sleep(30); sys.exit(0)
        if mode in ['invalidated', 'provider-refusal', 'unreadable-login']:
            if mode == 'provider-refusal':
                sys.stderr.write('aiq: using codex/invented\n')
            token = 'login-unreadable' if mode == 'unreadable-login' else 'account-not-found'
            sys.stderr.write('aiq: refused: ' + token + '\n'); sys.exit(78)
        if mode.startswith('refuse'):
            # As the person's router refuses: one line for a program, one for a person, and a code of its own.
            sys.stderr.write('aiq: refused: invented-token\naiq: invented-private-marker\n'); sys.exit(int(mode[6:]))
        if mode == 'stubborn':
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if mode in ['metadata', 'no_init']:
            emit(dict(type='system', subtype='future_startup_telemetry', session_id=sid))
        if mode != 'no_init':
            emit(dict(type='system', subtype='init', session_id='wrong' if mode == 'session' else sid,
                tools=['Bash'] if mode.startswith('background') else ['shell'] if mode == 'tools' else [], mcp_servers=['outside'] if mode == 'mcp' else [],
                permissionMode='default' if mode == 'permissions' else 'dontAsk'))
        line = json.loads(sys.stdin.readline())
        assert line['client_composed'] and line['session_id'] == sid
        text = line['message']['content']
        emit(dict(type='user', session_id=sid, message=dict(role='user', content='changed' if mode == 'ack' else text)))
        with open('ready', 'w') as ready: ready.write(str(os.getpid()))
        if mode == 'echo':
            history = 'native-session'
            if sys.argv[-2] == '--resume':
                assert open(history).read() == sid
            else:
                assert not os.path.exists(history)
                with open(history, 'w') as saved: saved.write(sid)
            result(text)
        elif mode == 'isolation':
            # Python/CoreFoundation create locale metadata; all other keys must be explicitly supplied.
            unexpected = set(os.environ) - {'ALLOWED', 'EXCLUDED_FD', 'EXCLUDED_BYTES', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING'}
            if unexpected:
                result('unexpected keys: ' + ','.join(sorted(unexpected))); sys.exit(0)
            assert os.environ['ALLOWED'] == 'invented'
            try: leaked = os.read(int(os.environ['EXCLUDED_FD']), 256) == os.environ['EXCLUDED_BYTES'].encode()
            except OSError: result('isolated')
            else: result('descriptor inherited' if leaked else 'isolated')
        elif mode == 'tool':
            emit(dict(type='assistant', session_id=sid, message=dict(content=[dict(type='tool_use', name='read_file')])))
        elif mode == 'truncated':
            print('{', end='', flush=True)
        elif mode == 'invalid':
            print('invented-private-marker', flush=True)
        elif mode == 'flood':
            sys.stdout.write('x' * (2 * 1024 * 1024 + 1)); sys.stdout.flush()
        elif mode == 'stderr':
            sys.stderr.write('invented-private-marker' * 400000); sys.stderr.flush()
        elif mode == 'large':
            # Larger than a pipe/read buffer: the parent must drain before interpreting process exit.
            result('a' * 200000)
        elif mode == 'error': result('invented-private-marker', True)
        elif mode.startswith('background'):
            emit(dict(type='system', subtype='task_started', session_id=sid))
            answer = json.dumps(dict(type='result', session_id=sid, subtype='success', is_error=False, result='first reply'))
            more = json.dumps(dict(type='system', subtype='init', session_id=sid, tools=['Bash'], mcp_servers=[]))
            tail = {'background-next': more + '\n', 'background-partial': more[:9]}.get(mode, '')
            os.write(1, (answer + '\n' + tail).encode())
            if mode == 'background-wait': time.sleep(30)
            if mode == 'background-failed': sys.exit(9)
        elif mode == 'abnormal':
            result(); sys.exit(9)
        elif mode in ['metadata', 'partial', 'stream_tool', 'stream_tool_delta', 'metadata_scope', 'metadata_hook', 'no_init', 'missing_result']:
            if mode == 'metadata':
                emit(dict(type='system', subtype='future_turn_telemetry', session_id=sid))
            if mode == 'metadata_scope':
                emit(dict(type='system', subtype='future_turn_telemetry', session_id=sid, tools=['Read']))
            if mode == 'metadata_hook':
                emit(dict(type='system', subtype='hook_started', session_id=sid))
            if mode in ['partial', 'stream_tool', 'stream_tool_delta']:
                emit(dict(type='stream_event', session_id=sid, event=dict(type='message_start', message=dict(content=[]))))
                emit(dict(type='stream_event', session_id=sid, event=dict(type='content_block_start',
                    content_block=dict(type='tool_use' if mode == 'stream_tool' else 'text', text=''))))
                emit(dict(type='stream_event', session_id=sid, event=dict(type='content_block_delta',
                    delta=dict(type='input_json_delta' if mode == 'stream_tool_delta' else 'text_delta', text='unfinished partial'))))
            if mode == 'missing_result':
                emit(dict(type='result', session_id=sid, subtype='success', is_error=False))
            else: result('invented final reply')
        elif mode.startswith('stop'):
            control = json.loads(sys.stdin.readline())
            assert control['request']['subtype'] == 'interrupt'
            if mode == 'stop_late': result('', True)
            emit(dict(type='control_response', response=dict(subtype='success',
                request_id='wrong' if mode == 'stop_bad_ack' else control['request_id'])))
            if mode == 'stop_context':
                emit(dict(type='user', message=dict(role='user', content='[Request interrupted by user]')))
            if mode == 'stop_empty':
                emit(dict(type='result', session_id=sid, subtype='success', is_error=False))
            elif mode != 'stop_late': result('', True)
        elif mode == 'stubborn':
            while True: time.sleep(1)
        elif mode == 'chatter':
            while True:
                emit(dict(type='rate_limit_event')); time.sleep(.02)
        """#
    }

    @Test func exactLinesAndNativeSessionSurviveProcessRestart() async throws {
        let fixture = try Fixture("echo")
        let text = "/literal @/invented/file\nCafé \"quoted\"\n\u{0001}"
        #expect(try await fixture.runner.run(text, resume: false) == .text(text))
        #expect(try await fixture.runner.run("next invented line", resume: true) == .text("next invented line"))
    }

    @Test(arguments: ["background-next", "background-partial", "background-wait"])
    func backgroundNotificationCannotReplaceACompletedAnswer(_ mode: String) async throws {
        let fixture = try Fixture(mode)
        #expect(try await fixture.runner.run("invented input", resume: false) == .text("first reply"))
    }

    @Test(arguments: ["background-failed", "session", "tools", "mcp", "permissions", "ack", "tool", "truncated", "invalid", "error", "abnormal", "flood", "stderr",
                      "metadata_scope", "metadata_hook", "no_init", "stream_tool", "stream_tool_delta", "missing_result"])
    func malformedOrIncompleteResponsesAreNeverPresentedAsReplies(_ mode: String) async throws {
        let fixture = try Fixture(mode)
        do {
            _ = try await fixture.runner.run("invented input", resume: false)
            Issue.record("An invalid engine response was accepted.")
        } catch let failure as ClaudeReadOnlyTurn.Failure {
            #expect(!failure.description.contains("invented-private-marker"))
        }
        await #expect(throws: ClaudeReadOnlyTurn.Failure.replacementRequired) {
            try await fixture.runner.run("replacement", resume: true)
        }
    }

    @Test func outputIsDrainedEvenWhenTheChildHasAlreadyExited() async throws {
        let fixture = try Fixture("large")
        #expect(try await fixture.runner.run("invented", resume: false) == .text(String(repeating: "a", count: 200000)))
    }

    @Test func aWorkerThatCannotBeJournaledNeverReceivesThePersonsLine() async throws {
        final class Worker: @unchecked Sendable {
            let lock = NSLock()
            private var saved: pid_t?
            var pid: pid_t? { lock.withLock { saved } }
            func saw(_ pid: pid_t) { lock.withLock { saved = pid } }
        }
        enum JournalFailure: Error { case unavailable }
        let worker = Worker()
        let fixture = try Fixture("echo", onSpawn: { pid in worker.saw(pid); throw JournalFailure.unavailable })
        await #expect(throws: ClaudeReadOnlyTurn.Failure.startFailed) {
            try await fixture.runner.run("This invented line must not be submitted.", resume: false)
        }
        let pid = try #require(worker.pid)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("ready").path))
        #expect(fixture.runner.processExitConfirmed)
    }

    @Test(arguments: ["metadata", "partial"])
    func systemMetadataAndPartialFramesDoNotReplaceTheFinalReply(_ mode: String) async throws {
        let fixture = try Fixture(mode)
        #expect(try await fixture.runner.run("invented", resume: false) == .text("invented final reply"))
    }

    @Test(arguments: ["stop_late", "stop_context", "stop_empty"])
    func interruptedEngineContextAndResultOrderingDoNotLoseStop(_ mode: String) async throws {
        let fixture = try Fixture(mode)
        let task = Task { try await fixture.runner.run("invented", resume: false) }
        let pid = try await fixture.ready()
        fixture.runner.stop()
        #expect(try await task.value == .interrupted)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func anUncorrelatedInterruptAcknowledgmentIsRefused() async throws {
        let fixture = try Fixture("stop_bad_ack")
        let task = Task { try await fixture.runner.run("invented", resume: false) }
        let pid = try await fixture.ready()
        fixture.runner.stop()
        await #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try await task.value }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    /// The person's router starts nothing when no account of theirs has quota (exit 75) or when it has nothing to
    /// start (exit 78), and prints no frame. The turn says which; any other program ending that way, or the
    /// router with another code, is a reply that never came.
    @Test func aRouterThatStartsNothingSaysWhyByItsExitCode() async throws {
        func failure(_ mode: String, routed: Bool, line: String = "invented question") async throws -> ClaudeReadOnlyTurn.Failure? {
            let fixture = try Fixture(mode, routed: routed)
            do { _ = try await fixture.runner.run(line, resume: false); return nil }
            catch let failure as ClaudeReadOnlyTurn.Failure {
                #expect(fixture.runner.processExitConfirmed && !failure.description.contains("invented"))
                return failure
            }
        }
        #expect(try await failure("refuse75", routed: true) == .routerNoQuota)
        #expect(try await failure("refuse78", routed: true) == .routerRefused)
        #expect(try await failure("invalidated", routed: true) == .routerAccountUnavailable)
        #expect(try await failure("unreadable-login", routed: true) == .authentication)
        #expect(try await failure("provider-refusal", routed: true) == .routerRefused)
        // A line longer than the pipe holds is still going in when the router ends: the code is read all the same.
        #expect(try await failure("refuse75", routed: true, line: String(repeating: "invented words ", count: 60_000)) == .routerNoQuota)
        #expect(try await failure("refuse1", routed: true) == .endedWithoutResult)
        #expect(try await failure("refuse75", routed: false) == .endedWithoutResult)
        #expect(ClaudeReadOnlyTurn.routerRefusal(nil) == nil && ClaudeReadOnlyTurn.routerRefusal(0) == nil)
    }

    @Test func environmentAndUnrelatedDescriptorsDoNotReachTheChild() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-excluded-\(UUID())")
        let marker = "invented excluded descriptor \(UUID())"
        try Data(marker.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = open(file.path, O_RDONLY)
        try #require(original >= 0)
        defer { close(original) }
        let excluded = fcntl(original, F_DUPFD, 64)
        try #require(excluded >= 64)
        defer { close(excluded) }
        let fixture = try Fixture("isolation", environment: ["ALLOWED": "invented", "EXCLUDED_FD": String(excluded), "EXCLUDED_BYTES": marker])
        let reply = try await fixture.runner.run("invented", resume: false)
        #expect(reply == .text("isolated"))
    }

    @Test func stopIsCorrelatedAndTheSessionIsReservedUntilConfirmedExit() async throws {
        let fixture = try Fixture("stop")
        let task = Task { try await fixture.runner.run("invented", resume: false) }
        let pid = try await fixture.ready()
        await #expect(throws: ClaudeReadOnlyTurn.Failure.busy) { try await fixture.runner.run("second", resume: true) }
        fixture.runner.stop(); fixture.runner.stop()
        #expect(try await task.value == .interrupted)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        await #expect(throws: ClaudeReadOnlyTurn.Failure.replacementRequired) { try await fixture.runner.run("second", resume: true) }
    }

    @Test func cancellationAlsoInterruptsAndConfirmsExit() async throws {
        let fixture = try Fixture("stop")
        let task = Task { try await fixture.runner.run("invented", resume: false) }
        let pid = try await fixture.ready()
        task.cancel()
        #expect(try await task.value == .interrupted)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func aPersonStopKillsAnUncooperativeChildBeforeReturning() async throws {
        let fixture = try Fixture("stubborn")
        let task = Task { try await fixture.runner.run("invented", resume: false) }
        let pid = try await fixture.ready()
        fixture.runner.stop()
        #expect(try await task.value == .interrupted)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test(arguments: ["silent", "chatter", "stubborn"])
    func silenceChatterAndAnIgnoredStopHaveBoundedLifetimes(_ mode: String) async throws {
        let fixture = try Fixture(mode, inactivity: .milliseconds(200), overall: .milliseconds(300))
        let began = ContinuousClock.now
        await #expect(throws: ClaudeReadOnlyTurn.Failure.deadline) { try await fixture.runner.run("invented", resume: false) }
        #expect(began.duration(to: .now) < .seconds(12))
    }
}

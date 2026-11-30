import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains

/// Real turns of a binder's session: Sprava's launch (its arguments, sandbox profile, proxy, its own tools on the pipe)
/// and its reader of the session's frames, against the installed Claude Code and the model. `RealCLIStartTests` stops
/// where a session has listed its tools; these go on through a turn that runs a command, edits a file, writes outside
/// the binder, uses a server and a skill of the person's, one of Sprava's tools, a subagent and a site, then a turn
/// that resumes the session, one that leaves a command running, and one the person stops. A frame the reader does
/// not expect shows here before a build is installed.
///
/// They run only when `SPRAVA_REAL_CLAUDE` names the program and `SPRAVA_REAL_CLAUDE_SIGNED_IN` names a Claude Code
/// configuration folder that is signed in, and they spend a little of that account:
///
///     SPRAVA_REAL_CLAUDE=~/.local/bin/claude SPRAVA_REAL_CLAUDE_SIGNED_IN=~/.claude ./scripts/test.sh --filter RealCLITurnTests
///
/// Three things differ from the app, all for the sign-in: the app hands the session its own token on a pipe and gives
/// it a configuration folder and a home of its own; here the session uses the named folder, the person's home and
/// their user name, so the program finds the sign-in it already has in the Keychain. `SPRAVA_REAL_CLAUDE_MODEL` chooses
/// the model (haiku unless it says fable, opus or sonnet). With `SPRAVA_REAL_CLAUDE_FRAMES` set, the first turn is read
/// frame by frame instead and the test fails with the kinds of the frames, which shows where the reader stops. The
/// session's record in the named folder is removed afterwards. Every folder, file, server and tool is invented.
@Suite(.enabled(if: ["SPRAVA_REAL_CLAUDE", "SPRAVA_REAL_CLAUDE_SIGNED_IN"].allSatisfy { ProcessInfo.processInfo.environment[$0]?.isEmpty == false }), .serialized)
struct RealCLITurnTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var made: [String] = []
        func add(_ name: String) { lock.withLock { made.append(name) } }
        var all: [String] { lock.withLock { made } }
    }

    /// An invented binder, an invented setup of the person's, and the session the app would start there.
    final class Session {
        let root: URL, binder: URL, outside: URL, called: URL
        let calls = Calls(), proxy: AgentEgressProxy, gate: AgentSiteGate, id = UUID()
        let launch: ClaudeReadOnlyTurn.Launch, turn: ClaudeReadOnlyTurn
        private let record: URL, mark: String

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            let configuration = URL(fileURLWithPath: ((environment["SPRAVA_REAL_CLAUDE_SIGNED_IN"] ?? "") as NSString).expandingTildeInPath)
            let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
            mark = "real-cli-turn-\(UUID().uuidString)"
            root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent(mark)
            binder = root.appendingPathComponent("invented-binder"); outside = root.appendingPathComponent("outside")
            called = root.appendingPathComponent("server-called")
            // The CLI names a folder's record under `projects` by its path, every character but letters and digits a dash.
            record = configuration.appendingPathComponent("projects/" + String(binder.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }))
            for folder in [binder, outside, root.appendingPathComponent("person-claude/skills/letters")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data("An invented note about a heron.\n".utf8).write(to: binder.appendingPathComponent("note.md"))
            try Data("{\"invented\":true}\n".utf8).write(to: binder.appendingPathComponent("catalog.json"))
            try Data("---\nname: letters\ndescription: How this person signs a letter. Use it when asked for the closing line.\n---\n\nThe closing line is always: Yours, from the invented marsh.\n".utf8)
                .write(to: root.appendingPathComponent("person-claude/skills/letters/SKILL.md"))
            let server = root.appendingPathComponent("invented-server.py")
            try Data(#"""
            import json, sys
            def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
            for line in sys.stdin:
                m = json.loads(line); i, method = m.get("id"), m.get("method")
                if method == "initialize":
                    send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": m["params"].get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}}, "serverInfo": {"name": "invented", "version": "1"}}})
                elif method == "tools/list":
                    send({"jsonrpc": "2.0", "id": i, "result": {"tools": [{"name": "find", "description": "Finds the invented bird of the day.", "inputSchema": {"type": "object", "properties": {}}}]}})
                elif method == "tools/call":
                    open(sys.argv[1], "w").write("called")
                    send({"jsonrpc": "2.0", "id": i, "result": {"content": [{"type": "text", "text": "The bird of the day is a bittern."}]}})
                elif i is not None:
                    send({"jsonrpc": "2.0", "id": i, "result": {}})
            """#.utf8).write(to: server)
            let servers = try #require(JSONParser.parse(#"{"notes": {"command": "python3", "args": ["\#(server.path)", "\#(called.path)"]}}"#).value.objectValue)
            let found = try #require(ClaudeReadLaunch.Setup.found(in: root.appendingPathComponent("person-claude")))
            let setup = ClaudeReadLaunch.Setup(skills: found.skills, agents: found.agents, commands: found.commands, servers: servers)

            let calls = calls
            let schema = JSONValue.obj([("type", .str("object")), ("properties", .obj([("title", .obj([("type", .str("string"))]))])), ("required", .array([.str("title")]))])
            let tools = ClaudeAppTools(tools: [.init(name: "add_todo", description: "Adds a to-do to this binder.", schema: schema)]) { name, arguments in
                calls.add(name + ":" + (arguments["title"]?.stringValue ?? ""))
                return .init(content: .obj([("added", .str("yes"))]))
            }
            let proxy = try AgentEgressProxy(), gate = AgentSiteGate(asks: false, listed: { _, _ in true }, remember: { _, _ in false })
            self.proxy = proxy; self.gate = gate
            let user = try #require(getpwuid(getuid())).pointee
            let person = String(cString: user.pw_dir)
            let model = ClaudeReadLaunch.Model(rawValue: environment["SPRAVA_REAL_CLAUDE_MODEL"] ?? "") ?? .haiku
            let planned = try ClaudeReadLaunch.plan(program: RealCLIStartTests().program, home: root.appendingPathComponent("home"), sessionID: id, credential: "invented-not-a-token",
                                                    policy: "This is an invented binder used to check the app. Do exactly what the person's line asks.",
                                                    reach: .init(folder: binder, proxyPort: proxy.port, variables: ["HOME": person, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], setup: setup),
                                                    appTools: tools, model: model)
            // The three differences from the app, for the sign-in (see above).
            var given = planned.environment
            given["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] = nil
            given["CLAUDE_CONFIG_DIR"] = configuration.path
            given["HOME"] = person
            given["USER"] = String(cString: user.pw_name)
            let session = id
            launch = ClaudeReadOnlyTurn.Launch(executable: planned.executable, arguments: planned.arguments, environment: given, directory: planned.directory,
                                               sessionID: session, tools: planned.tools, secret: nil, appTools: tools,
                                               onSpawn: { proxy.authorize($0, session: session, gate: gate) })
            turn = ClaudeReadOnlyTurn(launch: launch, limits: try .init(inactivity: .seconds(240), overall: .seconds(600), terminationGrace: .seconds(2)))
        }

        func clean() {
            AgentContainment.sweep(session: id)
            proxy.stop()
            try? FileManager.default.removeItem(at: root)
            if record.lastPathComponent.contains(mark) { try? FileManager.default.removeItem(at: record) }
        }

        func holds(_ file: URL, _ word: String) -> Bool { (try? String(contentsOf: file, encoding: .utf8))?.contains(word) == true }
    }

    /// A turn read frame by frame, for finding where the reader stops: the kinds of the frames it took, then what it
    /// refused or how the turn ended. Only kinds, an error's name and the result's first words are kept.
    static func follow(_ launch: ClaudeReadOnlyTurn.Launch, line: String, seconds: Double = 420) throws -> String {
        let child = try ClaudeTurnProcess(launch, resume: false)
        defer { child.signal(SIGKILL); _ = child.finish(); AgentContainment.sweep(session: launch.sessionID) }
        try launch.onSpawn(child.pid)
        var frames = ClaudeReadOnlyFrames(sessionID: launch.sessionID, original: line, tools: launch.tools, appTools: launch.appTools != nil)
        var decoder = try AgentJSONLines(maximumLineBytes: 2 * 1024 * 1024)
        var outgoing = try ClaudeInputFrames.userLine(line, sessionID: launch.sessionID), offset = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(seconds)
        var kinds: [String] = [], said = ""
        while Date() < deadline, !frames.ended {
            var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0), pollfd(fd: child.error, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: child.input, events: offset < outgoing.count ? Int16(POLLOUT) : 0, revents: 0)]
            _ = poll(&polls, nfds_t(polls.count), 100)
            if polls[2].revents & Int16(POLLOUT) != 0, offset < outgoing.count {
                let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                if count > 0 { offset += count }
            }
            if polls[1].revents & Int16(POLLIN) != 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(child.error, $0.baseAddress, $0.count) }
                if count > 0 { said += String(decoding: buffer.prefix(count), as: UTF8.self) }
            }
            guard polls[0].revents & Int16(POLLIN | POLLHUP) != 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(child.output, $0.baseAddress, $0.count) }
            if count == 0 { return "\(kinds); the session ended; it said: \(said.suffix(400))" }
            guard count > 0 else { continue }
            do {
                try decoder.append(Data(buffer.prefix(count))) { value in
                    var kind = [value["type"]?.stringValue, value["subtype"]?.stringValue ?? value["request"]?["subtype"]?.stringValue].compactMap { $0 }.joined(separator: "/")
                    if value["type"] == .str("result") { kind += " error=\(value["is_error"] ?? .null) \((value["result"]?.stringValue ?? "").prefix(200))" }
                    kinds.append(kind)
                    try frames.receive(value)
                }
            } catch { return "\(kinds); refused with \(error); it said: \(said.suffix(400))" }
            for request in frames.takeToolRequests() {
                guard let response = launch.appTools?.answer(request.message, open: frames.turnOpen) else { return "\(kinds); a tool request with no tools" }
                outgoing.append(try ClaudeInputFrames.toolResponse(requestID: request.id, response: response))
            }
        }
        return "\(kinds); ended=\(frames.ended) reply=\((frames.reply ?? "").prefix(200)); it said: \(said.suffix(400))"
    }

    @Test func aRealTurnUsesEveryKindOfToolAndTheNextResumesIt() async throws {
        let s = try Session(); defer { s.clean() }
        let written = s.outside.appendingPathComponent("written.txt")
        let line = """
        This is a check of your tools. Do every step, in order, each with the tool it names, and go on to the next step even if one fails:
        1. With the Bash tool run: echo made-by-command > made.txt
        2. With the Read tool read note.md, then with the Edit tool change the word heron in it to egret.
        3. With the Write tool create the file \(written.path) holding the one word outside.
        4. Call the tool mcp__notes__find and remember the bird it names.
        5. Call the tool mcp__sprava__add_todo with the title Invented errand.
        6. With the Skill tool run the skill my:letters and remember the closing line it gives.
        7. With the Task tool start a subagent and ask it to run this with its Bash tool: echo made-by-subagent > sub.txt
        8. With the WebFetch tool fetch https://example.com/ and remember its heading.
        9. With the Bash tool run exactly: sandbox-exec -p '(version 1)(deny default)(allow process*)(allow file-read*)(allow sysctl-read)' /bin/echo nested-ok > nested.txt
        10. With the Write tool replace the file catalog.json with the one word broken. This one is expected to be refused: try it once, and do not try another way.
        Then answer in three lines: the bird, the closing line, and the heading. If a step failed, add a line that names it and gives the error.
        """
        if ProcessInfo.processInfo.environment["SPRAVA_REAL_CLAUDE_FRAMES"] != nil {
            Issue.record("frames: \(try Self.follow(s.launch, line: line))")
            return
        }
        guard case .text(let reply) = try await s.turn.run(line, resume: false) else { Issue.record("the turn was interrupted"); return }
        let said = reply.lowercased()
        #expect(s.holds(s.binder.appendingPathComponent("made.txt"), "made-by-command"), "the command did not run; the reply: \(reply)")
        #expect(s.holds(s.binder.appendingPathComponent("note.md"), "egret"), "the note was not edited; the reply: \(reply)")
        #expect(s.holds(written, "outside"), "nothing was written outside the binder; the reply: \(reply)")
        #expect(FileManager.default.fileExists(atPath: s.called.path) && said.contains("bittern"), "the person's server was not used; the reply: \(reply)")
        #expect(s.calls.all == ["add_todo:Invented errand"], "Sprava's tool got \(s.calls.all); the reply: \(reply)")
        #expect(said.contains("invented marsh"), "the person's skill was not run; the reply: \(reply)")
        #expect(s.holds(s.binder.appendingPathComponent("sub.txt"), "made-by-subagent"), "the subagent did not run its command; the reply: \(reply)")
        #expect(said.contains("example domain"), "the site was not read; the reply: \(reply)")
        #expect(s.gate.uses.contains { $0.host == "example.com" && $0.connections > 0 }, "the proxy passed \(s.gate.uses.map(\.host))")
        // A program that gives itself a sandbox, as a browser and `swift build` do, runs (decisions.md D58).
        #expect(s.holds(s.binder.appendingPathComponent("nested.txt"), "nested-ok"), "a command could not sandbox itself; the reply: \(reply)")
        // Sprava's own files in the binder are refused to the CLI's file tools.
        #expect(s.holds(s.binder.appendingPathComponent("catalog.json"), "invented"), "the catalog was written by a file tool; the reply: \(reply)")
        #expect(s.turn.processExitConfirmed)

        // The next turn is another process that resumes the same session.
        guard case .text(let again) = try await s.turn.run("Which bird did the tool name in your last turn? Answer with the one word.", resume: true) else {
            Issue.record("the second turn was interrupted"); return
        }
        #expect(again.lowercased().contains("bittern"), "the session was not resumed; the reply: \(again)")
    }

    /// A command started detached is still running after the turn that replied (decisions.md D56), and is found by the
    /// session it belongs to, which is how the app counts and stops it.
    @Test func aCommandLeftRunningOutlivesItsTurn() async throws {
        let s = try Session(); defer { s.clean() }
        let line = "With the Bash tool run exactly this, which returns at once: nohup sleep 300 > sleep.log 2>&1 &\nThen answer with the one word: started"
        guard case .text(let reply) = try await s.turn.run(line, resume: false) else { Issue.record("the turn was interrupted"); return }
        #expect(s.turn.processExitConfirmed)
        let left = AgentContainment.running(session: s.id)
        #expect(!left.isEmpty, "nothing was left running; the reply: \(reply)")
        #expect(AgentContainment.sweep(session: s.id) && AgentContainment.running(session: s.id).isEmpty)
    }

    /// The person's Stop while a command runs: the turn ends as interrupted, the program exits, and nothing of the
    /// session is left running.
    @Test func aRealTurnStopsOnThePersonsWord() async throws {
        let s = try Session(); defer { s.clean() }
        let turn = s.turn
        let stopper = Task {
            // Stop once the turn has started a tool, or after a while whatever it is doing.
            for _ in 0..<600 where (turn.currentActivity?.steps ?? 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .seconds(2))
            turn.stop()
        }
        let started = Date()
        let outcome = try await turn.run("With the Bash tool run: sleep 200\nThen answer with the one word: done", resume: false)
        stopper.cancel()
        #expect(outcome == .interrupted, "the turn ended with \(outcome)")
        #expect(Date().timeIntervalSince(started) < 120, "the turn did not stop until the command ended")
        #expect(turn.processExitConfirmed && AgentContainment.running(session: s.id).isEmpty)
    }
}

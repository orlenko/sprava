import Darwin
import Foundation
import SpravaKit
import Synchronization
import Testing
@testable import Brains

/// A Codex turn through the person's router (decisions.md D62), against an invented router: a shell script that
/// writes down how it was started and prints the events the CLI prints. No installed CLI, account or network.
@Suite(.serialized) struct CodexTurnTests {
    static let thread = "0a1b2c3d-1111-4222-8333-444455556666"

    private final class Fixture: @unchecked Sendable {
        let directory: URL, router: ClaudeReadLaunch.Router
        init() throws {
            directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-turn-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("router")
            try Self.script.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            router = .init(program: script, home: directory.path, user: "invented", path: "/usr/bin:/bin")
        }
        deinit { try? FileManager.default.removeItem(at: directory) }

        func turn(_ mode: String, thread: String? = nil, tools: ClaudeAppTools? = nil, inactivity: Duration = .seconds(10), lingering: Duration = .seconds(10),
                  onThread: @escaping @Sendable (String) -> Void = { _ in }) throws -> CodexTurn {
            try CodexTurn(router: router, sessionID: UUID(), thread: thread, policy: "Invented instructions, with a \"quoted\" word\nand a second line.",
                          folder: directory, variables: ["FAKE_MODE": mode, "FAKE_DIR": directory.path, "CODEX_HOME": "/invented/elsewhere"], model: "gpt-invented",
                          appTools: tools, limits: try .init(inactivity: inactivity, overall: .seconds(30), terminationGrace: .milliseconds(200)),
                          lingering: lingering, onThread: onThread)
        }
        func read(_ name: String) -> String { (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func wait(for name: String) async throws {
            for _ in 0..<1000 {
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CodexTurn.Failure.startFailed
        }

        /// What the router was started with is kept one argument a line, between marks, since an argument holds newlines.
        static let script = #"""
        #!/bin/sh
        dir="$FAKE_DIR"
        for a in "$@"; do printf '<%s>\n' "$a"; done > "$dir/args"
        env | /usr/bin/sort > "$dir/env"
        started='{"type":"thread.started","thread_id":"0a1b2c3d-1111-4222-8333-444455556666"}'
        say() { printf '%s\n' "$1"; }
        case "$FAKE_MODE" in
        noquota) echo "router: refused: an invented reason" >&2; exit 75 ;;
        refused) exit 78 ;;
        esac
        /bin/cat > "$dir/line"
        case "$FAKE_MODE" in
        reply)
            say "$started"; say '{"type":"turn.started"}'
            say '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"I will look."}}'
            say '{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"/bin/ls","status":"in_progress"}}'
            say '{"type":"item.completed","item":{"id":"item_1","type":"command_execution","command":"/bin/ls","exit_code":0,"status":"completed"}}'
            say '{"type":"item.completed","item":{"id":"item_2","type":"a_kind_added_later","text":"ignored"}}'
            say '{"type":"item.completed","item":{"id":"item_3","type":"agent_message","text":"An invented reply."}}'
            say '{"type":"turn.completed","usage":{"input_tokens":1234,"cached_input_tokens":1000,"output_tokens":5}}' ;;
        tool)
            sock=$(/usr/bin/sed -n 's/^<mcp_servers\.sprava\.args=\["-U","\(.*\)"\]>$/\1/p' "$dir/args")
            /usr/bin/stat -f '%Lp' "$(/usr/bin/dirname "$sock")" > "$dir/mode"
            printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"bird","arguments":{"size":"small"}}}' | /usr/bin/nc -U "$sock" > "$dir/answer"
            say "$started"
            say '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Asked."}}'
            say '{"type":"turn.completed","usage":{"input_tokens":10}}' ;;
        limit)
            say "$started"
            say '{"type":"error","message":"You have hit your usage limit. Try again later."}'
            say '{"type":"turn.failed","error":{"message":"You have hit your usage limit. Try again later."}}'
            exit 1 ;;
        limit-after-work)
            say "$started"
            say '{"type":"item.started","item":{"id":"item_0","type":"file_change","changes":[{"path":"notes/a.md","kind":"update"}],"status":"in_progress"}}'
            say '{"type":"turn.failed","error":{"message":"usage limit reached"}}'
            exit 1 ;;
        limit-then-work)
            say "$started"
            say '{"type":"error","message":"usage limit reached"}'
            say '{"type":"item.started","item":{"id":"item_0","type":"command_execution","command":"/bin/ls","status":"in_progress"}}'
            exit 1 ;;
        fails-and-lingers)
            say "$started"
            say '{"type":"turn.failed","error":{"message":"an invented failure"}}'
            /bin/sleep 600 ;;
        late-stop)
            # A CLI that writes its reply as the signal to end arrives.
            trap 'say "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_0\",\"type\":\"agent_message\",\"text\":\"Finished as Stop came.\"}}"; say "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10}}"; exit 0' TERM
            say "$started"; echo ready > "$dir/ready"
            while :; do /bin/sleep 0.05; done ;;
        signin)
            say "$started"
            say '{"type":"turn.failed","error":{"message":"401 Unauthorized: sign in again"}}'
            exit 1 ;;
        broken)
            say "$started"
            say '{"type":"turn.failed","error":{"message":"an invented failure with a private word"}}'
            exit 1 ;;
        silent) exit 3 ;;
        nojson) say 'this is no event' ;;
        hang)
            say "$started"; echo ready > "$dir/ready"
            /bin/sleep 600 ;;
        lingers)
            say "$started"
            say '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Done, and still here."}}'
            say '{"type":"turn.completed","usage":{"input_tokens":10}}'
            /bin/sleep 600 ;;
        esac
        """#
    }

    private func arguments(_ fixture: Fixture) -> [String] {
        // Each argument was written as `<text>` and a newline; an argument's own newlines stay inside its marks.
        var out: [String] = [], current: String?
        for line in fixture.read("args").split(separator: "\n", omittingEmptySubsequences: false) {
            if current == nil, line.hasPrefix("<") { current = String(line.dropFirst()) } else if current != nil { current! += "\n" + line }
            if let text = current, text.hasSuffix(">") { out.append(String(text.dropLast())); current = nil }
        }
        return out
    }

    @Test func aTurnGoesThroughTheRouterAndItsReplyIsTheLastThingSaid() async throws {
        let fixture = try Fixture()
        let threads = Mutex<[String]>([])
        let turn = try fixture.turn("reply", onThread: { id in threads.withLock { $0.append(id) } })
        #expect(turn.currentThread == nil)
        let reply = try await turn.run("An invented line, starting with --json\nand a second.", resume: false)
        #expect(reply == .text("An invented reply.") && turn.processExitConfirmed)
        // The thread a first turn starts is kept, and told once.
        #expect(turn.currentThread == Self.thread && threads.withLock { $0 } == [Self.thread])
        #expect(turn.lastContext?.used == 1234 && turn.lastRan == ["/bin/ls"])
        // The line went in on standard input, whole, and never as an argument.
        #expect(fixture.read("line") == "An invented line, starting with --json\nand a second.")
        let arguments = arguments(fixture)
        #expect(arguments.prefix(6) == ["run", "codex", "--mode", "interactive", "--", "exec"])
        #expect(arguments.contains("--json") && arguments.contains("--skip-git-repo-check") && arguments.contains("--dangerously-bypass-approvals-and-sandbox"))
        #expect(arguments.last == "-" && !arguments.contains("resume") && !arguments.contains { $0.contains("An invented line") })
        let model = try #require(arguments.firstIndex(of: "-m"))
        #expect(arguments[model + 1] == "gpt-invented")
        // Sprava's instructions, as one value the CLI reads as a string.
        #expect(arguments.contains(#"developer_instructions="Invented instructions, with a \"quoted\" word\nand a second line.""#))
        // The person's home and name, the session's mark, and no account folder of Sprava's choosing.
        let environment = fixture.read("env")
        #expect(environment.contains("HOME=\(fixture.directory.path)\n") && environment.contains("USER=invented\n") && environment.contains("\(AgentContainment.variable)="))
        #expect(!environment.contains("CODEX_HOME"))
    }

    @Test func aLaterTurnContinuesTheThreadAndMayAskForAnotherAccount() async throws {
        let fixture = try Fixture()
        // A session whose thread the caller kept, started on another account after a limit.
        var router = fixture.router; router.next = true
        let turn = try CodexTurn(router: router, sessionID: UUID(), thread: Self.thread, policy: "", folder: fixture.directory,
                                 variables: ["FAKE_MODE": "reply", "FAKE_DIR": fixture.directory.path],
                                 limits: try .init(inactivity: .seconds(10), overall: .seconds(30), terminationGrace: .milliseconds(200)))
        #expect(try await turn.run("Again.", resume: true) == .text("An invented reply."))
        let arguments = arguments(fixture)
        #expect(arguments.prefix(9) == ["run", "codex", "--mode", "interactive", "--next", "--", "exec", "resume", Self.thread])
        #expect(!arguments.contains { $0.hasPrefix("developer_instructions=") || $0.hasPrefix("mcp_servers.") } && !arguments.contains("-m"))
        // A session with no thread yet has nothing to continue.
        let fresh = try fixture.turn("reply")
        await #expect(throws: CodexTurn.Failure.replacementRequired) { _ = try await fresh.run("Again.", resume: true) }
        // A thread's id that is no id is never passed on.
        #expect(throws: CodexLaunch.Refused.invalidInput) { _ = try fixture.turn("reply", thread: "--last") }
    }

    @Test func spravasToolsAnswerOnTheSocketWhileTheTurnRuns() async throws {
        let fixture = try Fixture()
        let calls = Mutex<[String]>([])
        let tools = ClaudeAppTools(tools: [.init(name: "bird", description: "Names an invented bird.", schema: .obj([("type", .str("object"))]))]) { name, arguments in
            calls.withLock { $0.append(name + ":" + (arguments["size"]?.stringValue ?? "")) }
            return .init(content: .obj([("bird", .str("bittern"))]))
        }
        let turn = try fixture.turn("tool", tools: tools)
        #expect(try await turn.run("Ask the tool.", resume: false) == .text("Asked."))
        #expect(calls.withLock { $0 } == ["bird:small"])
        let answer = try #require(try JSONParser.parse(Data(fixture.read("answer").utf8)).value.objectValue)
        #expect(answer["id"] == .int(1) && JSONWriter.compact(answer["result"] ?? .null).contains("bittern"))
        // The CLI is told to start the relay to a socket in a folder of the person's own.
        let arguments = arguments(fixture)
        #expect(arguments.contains(#"mcp_servers.sprava.command="/usr/bin/nc""#))
        let socket = try #require(arguments.first { $0.hasPrefix("mcp_servers.sprava.args=") }.map { String($0.dropFirst(#"mcp_servers.sprava.args=["-U",""#.count).dropLast(2)) })
        #expect(socket.utf8.count < 104)
        #expect(fixture.read("mode") == "700\n")
        // The turn's end takes the socket and its folder away.
        #expect(!FileManager.default.fileExists(atPath: (socket as NSString).deletingLastPathComponent))
    }

    @Test func aRouterThatStartedNothingAndALimitAreToldApart() async throws {
        let fixture = try Fixture()
        func failure(_ mode: String) async -> CodexTurn.Failure? {
            do { _ = try await fixture.turn(mode).run("An invented line.", resume: false); return nil }
            catch { return error as? CodexTurn.Failure }
        }
        #expect(await failure("noquota") == .routerNoQuota)
        #expect(await failure("refused") == .routerRefused)
        // A limit before anything ran can be tried again on another account; one after a change cannot.
        #expect(await failure("limit") == .usageLimit)
        #expect(await failure("limit-after-work") == .usageLimitMidTurn)
        // Also when the CLI spoke of the limit first and work followed.
        #expect(await failure("limit-then-work") == .usageLimitMidTurn)
        #expect(await failure("signin") == .authentication)
        #expect(await failure("broken") == .engineFailed)
        #expect(await failure("silent") == .endedWithoutResult)
        #expect(await failure("nojson") == .protocolMismatch)
        // No failure's text is the CLI's own.
        #expect(!"\(CodexTurn.Failure.engineFailed)".contains("private word"))
    }

    @Test func stopEndsTheCLIAndWhatItStarted() async throws {
        let fixture = try Fixture()
        let turn = try fixture.turn("hang")
        async let running = turn.run("An invented line.", resume: false)
        try await fixture.wait(for: "ready")
        #expect(turn.currentThread == Self.thread && !turn.processExitConfirmed)
        turn.stop()
        #expect(try await running == .interrupted && turn.processExitConfirmed)
        // A CLI that says nothing for too long is ended too, and that is no reply.
        let quiet = try fixture.turn("hang", inactivity: .milliseconds(300))
        await #expect(throws: CodexTurn.Failure.deadline) { _ = try await quiet.run("An invented line.", resume: false) }
    }

    @Test func aReplyStandsWhenTheCLIDoesNotEndByItself() async throws {
        let fixture = try Fixture()
        let turn = try fixture.turn("lingers", lingering: .milliseconds(300))
        #expect(try await turn.run("An invented line.", resume: false) == .text("Done, and still here."))
        #expect(turn.processExitConfirmed)
        // A failure the CLI stated is that failure, not a deadline, when the CLI stays.
        let failing = try fixture.turn("fails-and-lingers", lingering: .milliseconds(300))
        await #expect(throws: CodexTurn.Failure.engineFailed) { _ = try await failing.run("An invented line.", resume: false) }
    }

    @Test func aReplyFinishedAsStopCameIsKept() async throws {
        let fixture = try Fixture()
        let turn = try fixture.turn("late-stop")
        async let running = turn.run("An invented line.", resume: false)
        try await fixture.wait(for: "ready")
        turn.stop()
        let reply = try await running
        #expect(reply == .text("Finished as Stop came.") && turn.processExitConfirmed)
    }
}

/// The events of `codex exec --json`, and the launch's arguments. Invented data only.
@Suite struct CodexEventsTests {
    func event(_ text: String) throws -> JSONObject { try #require(try JSONParser.parse(Data(text.utf8)).value.objectValue) }

    @Test func eventsBecomeTheThreadTheReplyAndWhatTheTurnIsDoing() throws {
        var events = CodexEvents()
        try events.receive(event(#"{"type":"thread.started","thread_id":"0a1b2c3d-1111-4222-8333-444455556666"}"#))
        try events.receive(event(#"{"type":"turn.started"}"#))
        #expect(events.thread == "0a1b2c3d-1111-4222-8333-444455556666" && !events.ended && !events.worked)
        try events.receive(event(#"{"type":"item.started","item":{"id":"i1","type":"reasoning"}}"#))
        #expect(events.activity.doing == "Thinking")
        try events.receive(event(#"{"type":"item.started","item":{"id":"i2","type":"web_search","query":"an invented query"}}"#))
        #expect(events.activity.doing == "Searching the web" && events.activity.searches == 1 && events.worked)
        try events.receive(event(#"{"type":"item.started","item":{"id":"i3","type":"file_change","changes":[{"path":"notes/call.md","kind":"update"}]}}"#))
        #expect(events.activity.doing == "Changing \u{201C}call.md\u{201D}")
        try events.receive(event(#"{"type":"item.started","item":{"id":"i4","type":"mcp_tool_call","server":"sprava","tool":"add_todo","arguments":{}}}"#))
        #expect(events.activity.doing == "Updating the to-dos" && events.activity.steps == 3)
        try events.receive(event(#"{"type":"item.completed","item":{"id":"i4","type":"mcp_tool_call","server":"sprava","tool":"add_todo","status":"completed"}}"#))
        #expect(events.activity.steps == 3)
        // An empty message replaces nothing; an event with no item, or of an unknown kind, is passed over.
        try events.receive(event(#"{"type":"item.completed","item":{"id":"i5","type":"agent_message","text":"Kept."}}"#))
        try events.receive(event(#"{"type":"item.completed","item":{"id":"i6","type":"agent_message","text":""}}"#))
        try events.receive(event(#"{"type":"item.completed"}"#))
        try events.receive(event(#"{"type":"something.new","thread_id":"x"}"#))
        try events.receive(event(#"{"type":"turn.completed","usage":{"input_tokens":77}}"#))
        #expect(events.reply == "Kept." && events.completed && events.ended && events.failure == nil && events.contextTokens == 77)
        // A thread's id that is no id is a CLI this reader does not know.
        var odd = CodexEvents()
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try odd.receive(event(#"{"type":"thread.started","thread_id":"../x"}"#)) }
    }

    @Test func aFailureIsReadByItsWords() {
        #expect(CodexEvents.classify("You've hit your usage limit. Upgrade to continue.") == .usageLimit)
        #expect(CodexEvents.classify("Rate_limit_exceeded") == .usageLimit)
        #expect(CodexEvents.classify("Quota exceeded for this account") == .usageLimit)
        #expect(CodexEvents.classify("Not logged in. Run codex login.") == .authentication)
        #expect(CodexEvents.classify("stream disconnected before completion") == .engineFailed)
        // Only a message's start is read.
        #expect(CodexEvents.classify(String(repeating: "x", count: 5_000) + " usage limit") == .engineFailed)
    }

    @Test func aLaunchIsRefusedWhenItCouldNotBeSaidAsArguments() throws {
        let router = ClaudeReadLaunch.Router(program: URL(fileURLWithPath: "/opt/invented/bin/router"), home: "/Users/invented", user: "invented", path: "/usr/bin")
        let folder = URL(fileURLWithPath: "/Users/invented/binders/estate-example")
        func plan(policy: String = "", model: String? = nil, socket: String? = nil, tools: ClaudeAppTools? = nil) throws -> ClaudeReadOnlyTurn.Launch {
            try CodexLaunch.plan(router: router, sessionID: UUID(), thread: nil, policy: policy, folder: folder, model: model, appTools: tools, socket: socket)
        }
        let tools = ClaudeAppTools(tools: []) { _, _ in .init(content: .null) }
        #expect(throws: CodexLaunch.Refused.invalidInput) { _ = try plan(model: "gpt -c x=1") }
        #expect(throws: CodexLaunch.Refused.invalidInput) { _ = try plan(policy: String(repeating: "x", count: CodexLaunch.maximumPolicyBytes + 1)) }
        #expect(throws: CodexLaunch.Refused.invalidInput) { _ = try plan(socket: "/tmp/invented/t") }
        #expect(throws: CodexLaunch.Refused.invalidInput) { _ = try plan(socket: "/" + String(repeating: "s", count: 110), tools: tools) }
        let launch = try plan(policy: "", model: "gpt-6.2-invented")
        #expect(launch.routed && !launch.arguments.contains { $0.hasPrefix("developer_instructions=") })
        // A string as TOML reads it: quotes, backslashes and control characters escaped, other text as it is.
        #expect(CodexLaunch.toml("a \"b\" \\ c\n\td\u{1}é") == #""a \"b\" \\ c\n\td\u0001é""#)
        #expect(CodexLaunch.isThread("0a1b2c3d-1111-4222-8333-444455556666") && !CodexLaunch.isThread("--last") && !CodexLaunch.isThread(""))
    }

    @Test func aBoundLaunchUsesTheSelectedStoreAndCannotInheritARoutingBypass() throws {
        let prefix = ["run", "codex", "--account", "codex/invented", "--"]
        let router = ClaudeReadLaunch.Router(program: URL(fileURLWithPath: "/opt/invented/bin/router"), home: "/Users/invented",
                                             user: "invented", path: "/opt/invented/bin", bindingArguments: prefix,
                                             selectedModel: "gpt-invented", selectedEffort: "high", routingVariables: ["AIQ_CONFIG": "/invented/route.toml"])
        let launch = try CodexLaunch.plan(router: router, sessionID: UUID(), thread: nil, policy: "",
                                          folder: URL(fileURLWithPath: "/invented/binder"),
                                          variables: ["AIQ_CONFIG": "/invented/elsewhere.toml", "AIQ_DATA_DIR": "/invented/old-store",
                                                      "AIQ_BYPASS": "1", "AIQ_CHAIN": "invented-chain", "PATH": "/usr/bin"])
        #expect(Array(launch.arguments.prefix(prefix.count)) == prefix)
        #expect(launch.arguments.contains("gpt-invented"))
        #expect(launch.environment["AIQ_CONFIG"] == "/invented/route.toml" && launch.environment["PATH"] == "/opt/invented/bin")
        for key in ["AIQ_BYPASS", "AIQ_CHAIN", "AIQ_DATA_DIR"] {
            #expect(launch.environment[key] == nil)
        }
    }
}

/// Sprava's tools on a socket, asked as a relay asks. Invented data only.
@Suite struct AgentToolSocketTests {
    /// One request sent to the socket, and the line that comes back; nil when the socket answers nothing.
    func ask(_ path: String, _ line: String) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { return nil }
        let bytes = Array((line + "\n").utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { return nil }
        shutdown(fd, SHUT_WR)
        var out = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var poll = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&poll, 1, 5_000) > 0 else { break }
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            out.append(contentsOf: buffer.prefix(count))
        }
        return out.isEmpty ? nil : String(decoding: out, as: UTF8.self)
    }

    @Test func aToolRunsOnlyWhileTheTurnIsOpenAndTheSocketGoesWithTheSession() throws {
        let open = Mutex(true), calls = Mutex(0)
        let tools = ClaudeAppTools(tools: [.init(name: "bird", description: "Names an invented bird.", schema: .obj([("type", .str("object"))]))]) { _, _ in
            calls.withLock { $0 += 1 }
            return .init(content: .obj([("bird", .str("bittern"))]))
        }
        let served = try AgentToolSocket(tools: tools, open: { open.withLock { $0 } })
        let call = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"bird","arguments":{}}}"#
        #expect(ask(served.path, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)?.contains("Names an invented bird.") == true)
        #expect(ask(served.path, call)?.contains("bittern") == true && calls.withLock { $0 } == 1)
        // A notification gets no answer; a line that is no JSON ends the relay, with no answer either.
        #expect(ask(served.path, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(ask(served.path, "this is no request") == nil)
        // Between turns, and after Stop, a tool is refused and does nothing.
        open.withLock { $0 = false }
        #expect(ask(served.path, call)?.contains("this turn has stopped") == true && calls.withLock { $0 } == 1)
        // The file and its folder are the person's alone, and go when the session ends.
        var status = stat()
        #expect(stat(served.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        served.close()
        #expect(!FileManager.default.fileExists(atPath: served.path) && ask(served.path, call) == nil)
        // A base folder whose path is too long for a socket falls back to a short one.
        let long = try AgentToolSocket(tools: tools, base: NSTemporaryDirectory() + String(repeating: "long-folder/", count: 10), open: { true })
        defer { long.close() }
        #expect(long.path.hasPrefix("/tmp/sprava-tools-") && long.path.utf8.count < 104)
    }
}

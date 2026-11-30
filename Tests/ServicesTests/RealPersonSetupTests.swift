import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains
@testable import Services

/// A binder's session with what this Mac's person really keeps for Claude Code: the folders, the installed plugins and
/// the MCP servers `PersonClaudeSetup` finds, and the environment `PersonEnvironment` reads from their shell. It
/// starts the installed program with Sprava's whole launch in an invented folder, up to the point where the session
/// has listed its tools and servers, and stops there; the token is invented, so nothing is asked of a model. It
/// fails when Sprava's reader refuses the start or one of the person's servers did not connect, and prints counts
/// and each server's state. `RealCLIStartTests` does the same with an invented setup.
///
/// It runs only when `SPRAVA_REAL_CLAUDE` names the program and `SPRAVA_REAL_PERSON_SETUP` is set, since it starts
/// the person's own servers, as each of their terminal sessions does:
///
///     SPRAVA_REAL_CLAUDE=~/.local/bin/claude SPRAVA_REAL_PERSON_SETUP=1 ./scripts/test.sh --filter RealPersonSetupTests
///
/// Nothing of the setup is kept: no name, path or setting is written anywhere but the session's own folder under
/// `.build`, which is removed.
///
/// The second test is a whole turn with that setup, for the question the start cannot answer: does a plugin's skill
/// or one of the person's servers work when a binder's session calls it, started as Sprava starts it. It sends the line `SPRAVA_REAL_PERSON_LINE` gives, in an invented folder, with the session's rules
/// and the person's standing instructions as the app joins them, and prints the reply; `SPRAVA_REAL_PERSON_EXPECT`
/// names text the reply has to contain. It needs `SPRAVA_REAL_CLAUDE_SIGNED_IN` as `RealCLITurnTests` does, spends
/// a little of that account, and differs from the app in the same three things for the sign-in. The line is the
/// person's own, so what it asks for is theirs to choose: with an invented example,
///
///     SPRAVA_REAL_PERSON_LINE='Call the tool of the server named notes and answer with what it returned.' \
///     SPRAVA_REAL_PERSON_EXPECT=bittern
@Suite(.enabled(if: ["SPRAVA_REAL_CLAUDE", "SPRAVA_REAL_PERSON_SETUP"].allSatisfy { ProcessInfo.processInfo.environment[$0]?.isEmpty == false }), .serialized)
struct RealPersonSetupTests {
    @Test func aSessionWithThePersonsOwnSetupStarts() throws {
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        let root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent("real-person-setup-\(UUID().uuidString)")
        let binder = root.appendingPathComponent("invented-binder")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The folder names a server of its own, as a project's `.mcp.json` does. Its program is no server, so the
        // CLI lists it as failed: listed at all, the CLI was told of it.
        let named = "sprava-invented-folder-server"
        try Data(#"{"mcpServers":{"\#(named)":{"command":"/usr/bin/false"}}}"#.utf8).write(to: binder.appendingPathComponent(".mcp.json"))
        let setup = try #require(PersonClaudeSetup.launch(binder: binder))
        let program = URL(fileURLWithPath: ((ProcessInfo.processInfo.environment["SPRAVA_REAL_CLAUDE"] ?? "") as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let session = UUID()
        let launch = try ClaudeReadLaunch.plan(program: program, home: root.appendingPathComponent("home"), sessionID: session, credential: "invented-not-a-token",
                                               policy: "Invented policy.",
                                               reach: .init(folder: binder, proxyPort: 9, variables: PersonEnvironment.shared.forCommands(), setup: setup))
        let child = try ClaudeTurnProcess(launch, resume: false)
        defer { child.signal(SIGKILL); _ = child.finish(); AgentContainment.sweep(session: session) }
        var frames = ClaudeReadOnlyFrames(sessionID: session, original: "Invented line.", tools: launch.tools)
        var decoder = try AgentJSONLines(maximumLineBytes: 2 * 1024 * 1024)
        let outgoing = try ClaudeInputFrames.userLine("Invented line.", sessionID: session)
        var offset = 0, buffer = [UInt8](repeating: 0, count: 65536)
        var servers: [String: String] = [:], skills = 0, plugins = 0, tools = 0, refused: String?
        // A server that is slow to start holds the session's start back, for about half a minute at most.
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, !frames.initialized, refused == nil {
            var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: child.input, events: offset < outgoing.count ? Int16(POLLOUT) : 0, revents: 0)]
            _ = poll(&polls, nfds_t(polls.count), 100)
            if polls[1].revents & Int16(POLLOUT) != 0, offset < outgoing.count {
                let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                if count > 0 { offset += count }
            }
            _ = buffer.withUnsafeMutableBytes { Darwin.read(child.error, $0.baseAddress, $0.count) } // Counted by nobody, kept nowhere.
            guard polls[0].revents & Int16(POLLIN | POLLHUP) != 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(child.output, $0.baseAddress, $0.count) }
            if count == 0 { refused = "the session ended before its start"; break }
            guard count > 0 else { continue }
            do {
                try decoder.append(Data(buffer.prefix(count))) { value in
                    if value["subtype"] == .str("init") {
                        skills = value["skills"]?.arrayValue?.count ?? 0
                        plugins = value["plugins"]?.arrayValue?.count ?? 0
                        tools = value["tools"]?.arrayValue?.count ?? 0
                        for server in value["mcp_servers"]?.arrayValue ?? [] { if let name = server["name"]?.stringValue { servers[name] = server["status"]?.stringValue ?? "" } }
                    }
                    try frames.receive(value)
                }
            } catch { refused = "Sprava's reader refused a frame: \(error)" }
        }
        #expect(refused == nil && frames.initialized, "the session did not start: \(refused ?? "no start in two minutes")")
        print("RealPersonSetupTests: the launch was given \(setup); the session listed \(plugins) plugins, \(skills) skills, \(tools) tools and these servers: \(servers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        #expect(servers[named] != nil, "the server the folder names in .mcp.json was not given to the session")
        let down = servers.filter { $0.key != named && $0.value != "connected" }.keys.sorted()
        #expect(down.isEmpty, "servers of the person's that did not connect: \(down)")
    }

    @Test(.enabled(if: ["SPRAVA_REAL_CLAUDE_SIGNED_IN", "SPRAVA_REAL_PERSON_LINE"].allSatisfy { ProcessInfo.processInfo.environment[$0]?.isEmpty == false }))
    func aRealTurnWithThePersonsOwnSetupAnswersTheirLine() async throws {
        let environment = ProcessInfo.processInfo.environment
        let line = try #require(environment["SPRAVA_REAL_PERSON_LINE"])
        let configuration = URL(fileURLWithPath: ((environment["SPRAVA_REAL_CLAUDE_SIGNED_IN"] ?? "") as NSString).expandingTildeInPath)
        let program = URL(fileURLWithPath: ((environment["SPRAVA_REAL_CLAUDE"] ?? "") as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        let mark = "real-person-turn-\(UUID().uuidString)"
        let root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent(mark)
        let binder = root.appendingPathComponent("invented-binder")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        // The CLI names a folder's record under `projects` by its path, every character but letters and digits a dash.
        let record = configuration.appendingPathComponent("projects/" + String(binder.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }))
        let session = UUID()
        let proxy = try AgentEgressProxy(), gate = AgentSiteGate(asks: false, listed: { _, _ in true }, remember: { _, _ in false })
        defer {
            AgentContainment.sweep(session: session)
            proxy.stop()
            try? FileManager.default.removeItem(at: root)
            if record.lastPathComponent.contains(mark) { try? FileManager.default.removeItem(at: record) }
        }
        let user = try #require(getpwuid(getuid())).pointee
        let model = ClaudeReadLaunch.Model(rawValue: environment["SPRAVA_REAL_CLAUDE_MODEL"] ?? "") ?? .haiku
        let planned = try ClaudeReadLaunch.plan(program: program, home: root.appendingPathComponent("home"), sessionID: session, credential: "invented-not-a-token",
                                                policy: ClaudeConversationPolicy.session(todos: false, person: PersonClaudeSetup.instructions()),
                                                reach: .init(folder: binder, proxyPort: proxy.port, variables: PersonEnvironment.shared.forCommands(), setup: PersonClaudeSetup.launch()),
                                                model: model)
        var given = planned.environment
        given["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] = nil
        given["CLAUDE_CONFIG_DIR"] = configuration.path
        given["HOME"] = String(cString: user.pw_dir)
        given["USER"] = String(cString: user.pw_name)
        let launch = ClaudeReadOnlyTurn.Launch(executable: planned.executable, arguments: planned.arguments, environment: given, directory: planned.directory,
                                               sessionID: session, tools: planned.tools, secret: nil,
                                               onSpawn: { proxy.authorize($0, session: session, gate: gate) })
        if environment["SPRAVA_REAL_CLAUDE_FRAMES"]?.isEmpty == false {
            // What the session did, step by step, for a turn that failed or never ended: each tool it called and the
            // start of what came back. Printed here and kept nowhere.
            print("RealPersonSetupTests: \(try Self.follow(launch, line: line))")
            return
        }
        let turn = ClaudeReadOnlyTurn(launch: launch, limits: try .init(inactivity: .seconds(240), overall: .seconds(600), terminationGrace: .seconds(2)))

        guard case .text(let reply) = try await turn.run(line, resume: false) else { Issue.record("the turn was interrupted"); return }
        print("RealPersonSetupTests: the reply: \(reply.prefix(4000))")
        if let expected = environment["SPRAVA_REAL_PERSON_EXPECT"], !expected.isEmpty {
            #expect(reply.lowercased().contains(expected.lowercased()), "the reply does not contain what was expected")
        }
        #expect(turn.processExitConfirmed)
    }

    /// One turn read frame by frame through Sprava's reader, as a list of what happened and when.
    static func follow(_ launch: ClaudeReadOnlyTurn.Launch, line: String, seconds: Double = 240) throws -> String {
        let child = try ClaudeTurnProcess(launch, resume: false)
        defer { child.signal(SIGKILL); _ = child.finish(); AgentContainment.sweep(session: launch.sessionID) }
        try launch.onSpawn(child.pid)
        var frames = ClaudeReadOnlyFrames(sessionID: launch.sessionID, original: line, tools: launch.tools)
        var decoder = try AgentJSONLines(maximumLineBytes: 2 * 1024 * 1024)
        let outgoing = try ClaudeInputFrames.userLine(line, sessionID: launch.sessionID)
        var offset = 0, buffer = [UInt8](repeating: 0, count: 65536), steps: [String] = [], said = ""
        let started = Date(), deadline = started.addingTimeInterval(seconds)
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
            if count == 0 { steps.append("the session ended"); break }
            guard count > 0 else { continue }
            do {
                try decoder.append(Data(buffer.prefix(count))) { value in
                    var step = [value["type"]?.stringValue, value["subtype"]?.stringValue].compactMap { $0 }.joined(separator: "/")
                    for block in value["message"]?["content"]?.arrayValue ?? [] {
                        if block["type"] == .str("tool_use") { step += " calls \(block["name"]?.stringValue ?? "?")" }
                        if block["type"] == .str("tool_result") { step += " result error=\(block["is_error"] ?? .null) \(JSONWriter.compact(block["content"] ?? .null).prefix(300))" }
                        if block["type"] == .str("text") { step += " says \((block["text"]?.stringValue ?? "").prefix(300))" }
                    }
                    if value["type"] == .str("result") { step += " error=\(value["is_error"] ?? .null)" }
                    if value["type"] != .str("stream_event") { steps.append("\(Int(Date().timeIntervalSince(started)))s \(step)") }
                    try frames.receive(value)
                }
            } catch { steps.append("Sprava's reader refused a frame: \(error)"); break }
        }
        return steps.joined(separator: "\n") + "\nended=\(frames.ended); the program said: \(said.suffix(600))"
    }
}

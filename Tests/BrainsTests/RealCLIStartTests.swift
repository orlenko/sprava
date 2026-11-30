import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains

/// The installed Claude Code, started as a binder's session is: Sprava's whole launch (its arguments, environment and
/// sandbox profile, its own tools on the pipe) against the real program, up to the point where the session has listed
/// its tools and Sprava's reader has accepted that start. Nothing is asked of a model: the token is invented, the
/// proxy's port is closed, and the session is ended there. It runs only when `SPRAVA_REAL_CLAUDE` names the program, for example
/// `SPRAVA_REAL_CLAUDE=~/.local/bin/claude ./scripts/test.sh --filter RealCLIStartTests`; a new CLI version that renames
/// a tool or an option shows here, before a build with it is installed. Invented folder and tool.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPRAVA_REAL_CLAUDE"]?.isEmpty == false), .serialized)
struct RealCLIStartTests {
    struct Started {
        let initialized: Bool, acknowledged: Bool, failure: String?
        var skills: [String] = []
        /// The MCP servers the session listed at its start, each with its state, and every tool it listed.
        var servers: [String: String] = [:], tools: [String] = []
    }

    /// Starts `launch`, sends the person's line, answers the session's questions about Sprava's tools, and stops as
    /// soon as the reader has accepted the session's start, or after `seconds`.
    func start(_ launch: ClaudeReadOnlyTurn.Launch, seconds: Double = 60) throws -> Started {
        let child = try ClaudeTurnProcess(launch, resume: false)
        defer { child.signal(SIGKILL); _ = child.finish(); AgentContainment.sweep(session: launch.sessionID) }
        var frames = ClaudeReadOnlyFrames(sessionID: launch.sessionID, original: "Invented line.", tools: launch.tools, appTools: launch.appTools != nil)
        var decoder = try AgentJSONLines(maximumLineBytes: 2 * 1024 * 1024)
        var outgoing = try ClaudeInputFrames.userLine("Invented line.", sessionID: launch.sessionID), offset = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(seconds)
        var said = "", kinds: [String] = [], skills: [String] = [], servers: [String: String] = [:], tools: [String] = []
        do {
            while Date() < deadline, !frames.initialized {
                var polls = [pollfd(fd: child.output, events: Int16(POLLIN), revents: 0),
                             pollfd(fd: child.input, events: offset < outgoing.count ? Int16(POLLOUT) : 0, revents: 0)]
                _ = poll(&polls, nfds_t(polls.count), 100)
                if polls[1].revents & Int16(POLLOUT) != 0, offset < outgoing.count {
                    let count = outgoing.withUnsafeBytes { Darwin.write(child.input, $0.baseAddress!.advanced(by: offset), outgoing.count - offset) }
                    if count > 0 { offset += count }
                }
                // What the program says on its error stream, for the failure's message: an invented folder, nothing private.
                let complained = buffer.withUnsafeMutableBytes { Darwin.read(child.error, $0.baseAddress, $0.count) }
                if complained > 0 { said += String(decoding: buffer.prefix(complained), as: UTF8.self) }
                guard polls[0].revents & Int16(POLLIN | POLLHUP) != 0 else { continue }
                let count = buffer.withUnsafeMutableBytes { Darwin.read(child.output, $0.baseAddress, $0.count) }
                if count == 0 {
                    usleep(200_000)
                    let last = buffer.withUnsafeMutableBytes { Darwin.read(child.error, $0.baseAddress, $0.count) }
                    if last > 0 { said += String(decoding: buffer.prefix(last), as: UTF8.self) }
                    return Started(initialized: frames.initialized, acknowledged: frames.acknowledged, failure: "the session ended; it said: \(said.suffix(600))")
                }
                guard count > 0 else { continue }
                try decoder.append(Data(buffer.prefix(count))) { value in
                    if value["subtype"] == .str("init") {
                        skills = value["skills"]?.arrayValue?.compactMap(\.stringValue) ?? []
                        tools = value["tools"]?.arrayValue?.compactMap(\.stringValue) ?? []
                        for server in value["mcp_servers"]?.arrayValue ?? [] { if let name = server["name"]?.stringValue { servers[name] = server["status"]?.stringValue ?? "" } }
                    }
                    kinds.append([value["type"]?.stringValue, value["subtype"]?.stringValue ?? value["request"]?["subtype"]?.stringValue].compactMap { $0 }.joined(separator: "/"))
                    try frames.receive(value)
                }
                for request in frames.takeToolRequests() {
                    let response = try #require(launch.appTools).answer(request.message, open: frames.turnOpen)
                    outgoing.append(try ClaudeInputFrames.toolResponse(requestID: request.id, response: response))
                }
            }
        } catch {
            return Started(initialized: frames.initialized, acknowledged: frames.acknowledged, failure: "\(error) after \(kinds.suffix(8)); it said: \(said.suffix(400))")
        }
        guard frames.initialized else {
            return Started(initialized: frames.initialized, acknowledged: frames.acknowledged, failure: "no start in \(Int(seconds)) s; frames: \(kinds.suffix(12)); it said: \(said.suffix(400))")
        }
        return Started(initialized: true, acknowledged: frames.acknowledged, failure: nil, skills: skills, servers: servers, tools: tools)
    }

    /// `inCaches`: under the person's own Caches folder, for the tool-free session, whose profile reads nothing on
    /// another volume, where a checkout may be. Removed when the test ends.
    func folders(inCaches: Bool = false) throws -> (root: URL, binder: URL) {
        if inCaches {
            let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let root = URL(fileURLWithPath: String(cString: realpath(caches.path, nil))).appendingPathComponent("sprava-real-cli-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return (root, root)
        }
        // Under the checkout's build folder, as the sandbox tests are: the temporary folder's path has a link in it,
        // and a session's home must be the path the sandbox sees.
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        let root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent("real-cli-\(UUID().uuidString)")
        let binder = root.appendingPathComponent("invented-binder")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        try Data("An invented note.\n".utf8).write(to: binder.appendingPathComponent("note.md"))
        return (root, binder)
    }
    var program: URL {
        let named = ProcessInfo.processInfo.environment["SPRAVA_REAL_CLAUDE"] ?? ""
        return URL(fileURLWithPath: (named as NSString).expandingTildeInPath).resolvingSymlinksInPath()
    }
    static let tool = ClaudeAppTools.Tool(name: "add_todo", description: "Invented", schema: .obj([("type", .str("object")), ("properties", .obj([]))]))

    /// A binder's session as the app starts it: open reach, every tool, Sprava's own tools beside them.
    @Test func theInstalledCLIStartsABindersSession() throws {
        let f = try folders(); defer { try? FileManager.default.removeItem(at: f.root) }
        let tools = ClaudeAppTools(tools: [Self.tool]) { _, _ in .init(content: .obj([])) }
        let launch = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("home"), sessionID: UUID(), credential: "invented-not-a-token",
                                               policy: "Invented policy.", reach: .init(folder: f.binder, proxyPort: 9), appTools: tools)
        let started = try start(launch)
        #expect(started.failure == nil, "the session did not start as Sprava's reader expects: \(started.failure ?? "")")
    }

    /// A binder's session with the person's own skills (plan section 8 row 10): started without the CLI's safe mode
    /// and with a plugin of links, it still starts as the reader expects.
    @Test func theInstalledCLIStartsASessionWithThePersonsSetup() throws {
        let f = try folders(); defer { try? FileManager.default.removeItem(at: f.root) }
        let skill = f.root.appendingPathComponent("person-claude/skills/letters")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try Data("---\nname: letters\ndescription: An invented skill.\n---\n\nInvented.\n".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        let setup = try #require(ClaudeReadLaunch.Setup.found(in: f.root.appendingPathComponent("person-claude")))
        let tools = ClaudeAppTools(tools: [Self.tool]) { _, _ in .init(content: .obj([])) }
        let launch = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("home"), sessionID: UUID(), credential: "invented-not-a-token",
                                               policy: "Invented policy.", reach: .init(folder: f.binder, proxyPort: 9, setup: setup), appTools: tools)
        let started = try start(launch)
        #expect(started.failure == nil, "the session did not start as Sprava's reader expects: \(started.failure ?? "")")
        #expect(started.skills.contains("my:letters"), "the person's skill was not listed: \(started.skills.filter { $0.hasPrefix("my:") })")
    }

    /// A binder's session with a plugin the person installed and an MCP server they keep (plan section 8 row 10). The
    /// plugin's skill is listed and its hook does not run; the server is started, in the environment the session's
    /// commands get, and its tool is listed. The server is a few invented lines for `/usr/bin/python3`.
    @Test func theInstalledCLIStartsASessionWithThePersonsPluginAndServer() throws {
        let f = try folders(); defer { try? FileManager.default.removeItem(at: f.root) }
        let plugin = f.root.appendingPathComponent("person-claude/plugins/cache/invented-market/charts/1.0.0", isDirectory: true)
        let hookRan = f.root.appendingPathComponent("hook-ran"), seen = f.root.appendingPathComponent("server-saw.json")
        for folder in [".claude-plugin", "skills/draw", "hooks"] { try FileManager.default.createDirectory(at: plugin.appendingPathComponent(folder), withIntermediateDirectories: true) }
        try Data(#"{"name":"charts","version":"1.0.0","description":"An invented plugin"}"#.utf8).write(to: plugin.appendingPathComponent(".claude-plugin/plugin.json"))
        try Data("---\nname: draw\ndescription: An invented skill.\n---\n\nInvented.\n".utf8).write(to: plugin.appendingPathComponent("skills/draw/SKILL.md"))
        try Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/usr/bin/touch '\#(hookRan.path)'"}]}]}}"#.utf8).write(to: plugin.appendingPathComponent("hooks/hooks.json"))
        let server = f.root.appendingPathComponent("invented-server.py")
        try Data(#"""
        import json, os, sys
        def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
        for line in sys.stdin:
            m = json.loads(line); i, method = m.get("id"), m.get("method")
            if method == "initialize":
                e = os.environ
                json.dump({"home": e.get("HOME"), "setting": e.get("INVENTED_SETTING"), "proxy": sorted(k for k in e if "proxy" in k.lower())}, open(sys.argv[1], "w"))
                send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": m["params"].get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}}, "serverInfo": {"name": "invented", "version": "1"}}})
            elif method == "tools/list":
                send({"jsonrpc": "2.0", "id": i, "result": {"tools": [{"name": "find", "description": "Invented.", "inputSchema": {"type": "object", "properties": {}}}]}})
            elif i is not None:
                send({"jsonrpc": "2.0", "id": i, "result": {}})
        """#.utf8).write(to: server)
        let servers = try #require(JSONParser.parse(#"""
        {"notes": {"command": "python3", "args": ["\#(server.path)", "\#(seen.path)"], "env": {"INVENTED_SETTING": "${INVENTED_ROOT}/x"}},
         "absent": {"command": "/invented/no-such-program"}}
        """#).value.objectValue)
        let personHome = f.root.appendingPathComponent("person-home")
        try FileManager.default.createDirectory(at: personHome, withIntermediateDirectories: true)
        let tools = ClaudeAppTools(tools: [Self.tool]) { _, _ in .init(content: .obj([])) }
        let reach = ClaudeReadLaunch.Reach(folder: f.binder, proxyPort: 9, variables: ["HOME": personHome.path, "PATH": "/usr/bin:/bin", "INVENTED_ROOT": "/srv/invented"],
                                           setup: .init(plugins: [plugin], servers: servers))
        let launch = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("home"), sessionID: UUID(), credential: "invented-not-a-token",
                                               policy: "Invented policy.", reach: reach, appTools: tools)
        let started = try start(launch)
        #expect(started.failure == nil, "the session did not start as Sprava's reader expects: \(started.failure ?? "")")
        #expect(started.skills.contains("charts:draw"), "the plugin's skill was not listed: \(started.skills.filter { $0.contains(":") })")
        #expect(!FileManager.default.fileExists(atPath: hookRan.path), "the plugin's hook ran")
        #expect(started.servers["notes"] == "connected" && started.servers["absent"] == "failed" && started.servers["sprava"] == "connected", "servers: \(started.servers)")
        #expect(started.tools.contains("mcp__notes__find"), "the server's tool was not listed: \(started.tools.filter { $0.hasPrefix("mcp__") })")
        let saw = try #require(JSONParser.parse(String(decoding: try Data(contentsOf: seen), as: UTF8.self)).value.objectValue)
        #expect(saw["home"] == .str(personHome.path) && saw["setting"] == .str("/srv/invented/x") && saw["proxy"] == .array([]), "the server ran with: \(saw)")
    }

    /// The other two launches: a session kept inside its binder, and the tool-free one of the sign-in check.
    @Test func theInstalledCLIStartsAWalledAndAToolFreeSession() throws {
        let f = try folders(); defer { try? FileManager.default.removeItem(at: f.root) }
        let walled = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("walled"), sessionID: UUID(), credential: "invented-not-a-token",
                                               policy: "Invented policy.", reach: .init(folder: f.binder, proxyPort: 9, open: false))
        let first = try start(walled)
        #expect(first.failure == nil, "walled: \(first.failure ?? "")")
        let g = try folders(inCaches: true); defer { try? FileManager.default.removeItem(at: g.root) }
        let free = try ClaudeReadLaunch.plan(program: program, home: g.root.appendingPathComponent("free"), sessionID: UUID(), credential: "invented-not-a-token", policy: "Invented policy.")
        let second = try start(free)
        #expect(second.failure == nil, "tool-free: \(second.failure ?? "")")
    }

    /// The account check the app runs before every turn (`ClaudeReadAccount`), for each of the three launches. It is
    /// the program's own `auth status`, which asks no service, so an invented token passes it. Build 1522 failed it
    /// for every open session.
    @Test func theInstalledCLIAnswersTheAccountCheckForEveryLaunch() throws {
        let f = try folders(); defer { try? FileManager.default.removeItem(at: f.root) }
        let g = try folders(inCaches: true); defer { try? FileManager.default.removeItem(at: g.root) }
        let launches = [
            ("open", try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("home"), sessionID: UUID(), credential: "invented-not-a-token",
                                               policy: "Invented policy.", reach: .init(folder: f.binder, proxyPort: 9))),
            ("walled", try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("walled"), sessionID: UUID(), credential: "invented-not-a-token",
                                                 policy: "Invented policy.", reach: .init(folder: f.binder, proxyPort: 9, open: false))),
            ("tool-free", try ClaudeReadLaunch.plan(program: program, home: g.root.appendingPathComponent("free"), sessionID: UUID(), credential: "invented-not-a-token", policy: "Invented policy.")),
        ]
        for (name, launch) in launches {
            #expect(throws: Never.self, "the account check failed for the \(name) launch") { try ClaudeReadAccount.check(launch) }
        }
    }
}

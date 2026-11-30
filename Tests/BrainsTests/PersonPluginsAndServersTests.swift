import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains

/// The plugins the person installed and the MCP servers they keep, in a binder's session (plan section 8 row 10,
/// decisions.md D57). Every folder, server, name and value here is invented.
@Suite struct PersonPluginsAndServersTests {
    typealias Fixture = ClaudeBinderToolsTests.Fixture
    let program = URL(fileURLWithPath: "/opt/invented/2.1.332")

    func values(after option: String, in arguments: [String]) -> [String] {
        arguments.indices.filter { arguments[$0] == option }.map { arguments[$0 + 1] }
    }
    func object(_ json: String) throws -> JSONObject { try #require(JSONParser.parse(json).value.objectValue) }

    @Test func anOpenSessionLoadsThePersonsPluginsAndServers() throws {
        let f = try Fixture(open: true); defer { f.clean() }
        let plugins = ["plugins/cache/invented-market/letters/1.0.0", "plugins/cache/invented-market/charts/2.1.0"].map {
            f.root.appendingPathComponent("person-claude/" + $0, isDirectory: true)
        } + [URL(fileURLWithPath: "/invented/with\u{07}bell/1.0.0", isDirectory: true)]
        let servers = try object(#"""
        {"notes": {"type": "stdio", "command": "/opt/invented/a=b/npx", "args": ["-y", "invented-notes-server", "--root", "${INVENTED_ROOT}/notes"],
                   "env": {"NOTES_SETTING": "invented-value", "PATH": "/opt/own/bin", "CACHE": "${HOME}/.cache/${ABSENT:-plain}/${ABSENT_TOO}"}},
         "far": {"type": "http", "url": "https://mcp.example.invalid/${INVENTED_ROOT:-x}", "headers": {"X-Invented": "invented-header"}},
         "has space": {"command": "one"}, "sprava": {"command": "two"}, "a__b": {"command": "three"}, "listed": "not an object"}
        """#)
        let setup = ClaudeReadLaunch.Setup(plugins: plugins, servers: servers)
        let home = f.root.appendingPathComponent("open")
        let variables = ["HOME": "/Users/invented", "PATH": "/opt/invented/bin:/usr/bin", "INVENTED_ROOT": "/srv/invented"]
        let plan = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                             reach: .init(folder: f.binder, proxyPort: 4242, variables: variables, setup: setup))
        let real = String(cString: realpath(home.path, nil))
        // Each plugin is loaded from where the person installed it; a path no command line should carry is left
        // out. With no folders of the person's, the plugin of links is not loaded.
        #expect(values(after: "--plugin-dir", in: plan.arguments) == plugins.prefix(2).map(\.path))
        #expect(!plan.arguments.contains("--safe-mode") && plan.arguments.contains("--restricted") && plan.tools.contains("Skill"))
        // Hooks stay off, a plugin's included, and no server loads but the ones named here.
        #expect(values(after: "--settings", in: plan.arguments).first?.hasPrefix("{\"disableAllHooks\":true,") == true && plan.arguments.contains("--strict-mcp-config"))
        let at = try #require(plan.arguments.firstIndex(of: "--mcp-config"))
        #expect(plan.arguments[at + 1] == "{\"mcpServers\":{}}" && plan.arguments[at + 2] == real + "/person-servers.json" && plan.arguments[at + 3] == "--settings")
        // Only the servers with a name their tools can carry, each allowed by that name.
        let allowed = try #require(values(after: "--allowedTools", in: plan.arguments).first).split(separator: ",").map(String.init)
        #expect(allowed.filter { $0.hasPrefix("mcp__") } == ["mcp__notes", "mcp__far"])
        // No setting of a server is on the command line or in the environment.
        #expect(!plan.arguments.joined(separator: " ").contains("invented-value") && !plan.environment.values.contains { $0.contains("invented-value") })

        let file = URL(fileURLWithPath: real + "/person-servers.json")
        var info = stat()
        #expect(lstat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        let written = try #require(try object(String(decoding: Data(contentsOf: file), as: UTF8.self))["mcpServers"]?.objectValue)
        #expect(written.keys == ["notes", "far"])
        // A program is started by a shell line that drops the names that lead to Sprava's proxy and becomes the
        // program, whatever its name; it runs in the environment the session's commands get, with its own settings
        // over that and its `${NAME}` places filled in.
        let notes = try #require(written["notes"]?.objectValue)
        #expect(notes["type"] == .str("stdio") && notes["command"] == .str("/bin/sh"))
        #expect(notes["args"]?.arrayValue?.compactMap(\.stringValue) == ["-c", "unset HTTPS_PROXY HTTP_PROXY https_proxy http_proxy NODE_USE_ENV_PROXY NO_PROXY no_proxy; exec \"$@\"", "sprava-server",
                                                                        "/opt/invented/a=b/npx", "-y", "invented-notes-server", "--root", "/srv/invented/notes"])
        let environment = try #require(notes["env"]?.objectValue)
        #expect(environment["HOME"] == .str("/Users/invented") && environment["PATH"] == .str("/opt/own/bin") && environment["INVENTED_ROOT"] == .str("/srv/invented"))
        #expect(environment["NOTES_SETTING"] == .str("invented-value") && environment["CACHE"] == .str("/Users/invented/.cache/plain/${ABSENT_TOO}"))
        // A server reached over the network is passed as written, with its places filled in.
        #expect(written["far"] == .obj([("type", .str("http")), ("url", .str("https://mcp.example.invalid//srv/invented")), ("headers", .obj([("X-Invented", .str("invented-header"))]))]))
        // A description of the setup names no server and none of its settings.
        #expect(!String(describing: setup).contains("notes") && !String(reflecting: setup).contains("invented") && !"\(Mirror(reflecting: setup).children.map { "\($0)" })".contains("notes"))

        // The next turn, after the person removed their servers: nothing of them stays in the session's home.
        let next = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                             reach: .init(folder: f.binder, proxyPort: 4242, variables: variables, setup: .init(plugins: [plugins[0]])))
        #expect(!next.arguments.contains(file.path) && !next.arguments.contains { $0.hasPrefix("mcp__") })
        #expect(try String(decoding: Data(contentsOf: file), as: UTF8.self) == "{\"mcpServers\":{}}")
        // A session kept inside its binder is given none of this.
        let walled = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("walled"), sessionID: UUID(), credential: "invented", policy: "p",
                                               reach: .init(folder: f.binder, proxyPort: 4242, variables: variables, open: false, setup: setup))
        #expect(!walled.arguments.contains { $0.contains("mcp__") } && walled.arguments.contains("--safe-mode") && !walled.arguments.contains("--plugin-dir"))
        // A server the person runs on this Mac is reached directly, past the proxy that passes only public hosts.
        #expect(plan.environment["NO_PROXY"] == "127.0.0.1,localhost,::1" && plan.environment["no_proxy"] == plan.environment["NO_PROXY"])
        #expect(plan.environment["HTTPS_PROXY"] == "http://127.0.0.1:4242" && walled.environment["NO_PROXY"] == nil && walled.environment["no_proxy"] == nil)
    }

    @Test func thePersonsFoldersAndPluginsLoadTogether() throws {
        let f = try Fixture(open: true); defer { f.clean() }
        let skills = f.root.appendingPathComponent("person-claude/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let plugin = f.root.appendingPathComponent("person-claude/plugins/cache/invented-market/letters/1.0.0", isDirectory: true)
        let home = f.root.appendingPathComponent("open")
        let plan = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                             reach: .init(folder: f.binder, proxyPort: 4242, setup: .init(skills: skills, plugins: [plugin])))
        #expect(values(after: "--plugin-dir", in: plan.arguments) == [String(cString: realpath(home.path, nil)) + "/person/my", plugin.path])
    }

    // The frames of a turn that calls a tool of a server the person keeps, in the shapes CLI 2.1.332 sent with an
    // invented server (2026-11-29): the start lists each server and its tools, and the call is an ordinary tool call.
    @Test func aTurnThatUsesAServerOfThePersonsReachesItsReply() throws {
        let session = UUID(), id = session.uuidString.lowercased()
        let tools = Set(ClaudeReadLaunch.tools + ["Skill"])
        func started(listed: String, extra: [String] = ["mcp__notes__find"]) throws -> ClaudeReadOnlyFrames {
            var frames = ClaudeReadOnlyFrames(sessionID: session, original: "Find the note", tools: tools)
            let list = (tools.sorted() + extra).map { "\"\($0)\"" }.joined(separator: ",")
            try frames.receive(object(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":[\#(list)],"mcp_servers":[\#(listed)],"permissionMode":"default"}"#))
            try frames.receive(object(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"isReplay":true,"message":{"role":"user","content":"Find the note"}}"#))
            return frames
        }
        let listed = #"{"name":"notes","status":"connected","source":"dynamic"},{"name":"far","status":"failed","source":"dynamic"}"#
        func call(_ tool: String) -> String {
            #"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"m1","name":"\#(tool)","input":{}}]}}"#
        }
        var frames = try started(listed: listed)
        try frames.receive(object(call("mcp__notes__find")))
        #expect(frames.activity.doing == "Using \u{201C}notes\u{201D}")
        try frames.receive(object(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"m1","content":[{"type":"text","text":"Invented."}]}]}}"#))
        // What the CLI says of a server after the start does not end the turn.
        try frames.receive(object(#"{"type":"system","subtype":"mcp_status","session_id":"\#(id)","mcp_servers":[{"name":"far","status":"connected"}]}"#))
        try frames.receive(object(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"text","text":"Found."}]}}"#))
        try frames.receive(object(#"{"type":"result","subtype":"success","is_error":false,"session_id":"\#(id)","result":"Found."}"#))
        #expect(frames.reply == "Found." && frames.ended)

        // The reader keeps no list of the person's servers: a session with a shell may list and call what its CLI
        // gives it, such as a tool a plugin adds, and what the CLI says of servers after the start ends nothing.
        var other = try started(listed: listed + #",{"name":"added","status":"connected"}"#, extra: ["mcp__added__draw"])
        try other.receive(object(call("mcp__added__draw")))
        var none = try started(listed: "", extra: [])
        try none.receive(object(#"{"type":"system","subtype":"mcp_status","session_id":"\#(id)"}"#))
        // A session without a shell is still held to its list: no server but Sprava's, and no tool it was not offered.
        var bare = ClaudeReadOnlyFrames(sessionID: session, original: "Find the note", tools: ["Read"])
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) {
            try bare.receive(object(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":["Read"],"mcp_servers":[\#(listed)],"permissionMode":"dontAsk"}"#))
        }
        var read = ClaudeReadOnlyFrames(sessionID: session, original: "Find the note", tools: ["Read"])
        try read.receive(object(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":["Read"],"mcp_servers":[],"permissionMode":"dontAsk"}"#))
        try read.receive(object(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"isReplay":true,"message":{"role":"user","content":"Find the note"}}"#))
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try read.receive(object(call("mcp__notes__find"))) }
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try read.receive(object(#"{"type":"system","subtype":"mcp_status","session_id":"\#(id)"}"#)) }

        // With Sprava's own tools as well: its server has to be connected, whatever the person's are.
        let app = #"{"name":"sprava","status":"connected"}"#
        func withApp(_ listed: String) throws {
            var frames = ClaudeReadOnlyFrames(sessionID: session, original: "x", tools: tools, appTools: true)
            let list = tools.sorted().map { "\"\($0)\"" }.joined(separator: ",")
            try frames.receive(object(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":[\#(list)],"mcp_servers":[\#(listed)],"permissionMode":"default"}"#))
        }
        try withApp(app + #",{"name":"notes","status":"pending"}"#)
        try withApp(app)
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try withApp(#"{"name":"notes","status":"connected"}"#) }
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try withApp(#"{"name":"sprava","status":"failed"},{"name":"notes","status":"connected"}"#) }
    }

    @Test func aServersPlacesAreFilledInFromTheCommandsEnvironment() {
        let variables = ["HOME": "/Users/invented", "EMPTY": ""]
        #expect(ClaudeReadLaunch.filledIn("${HOME}/a/${HOME:-b}", from: variables) == "/Users/invented/a//Users/invented")
        #expect(ClaudeReadLaunch.filledIn("${ABSENT:-}|${ABSENT:-with space}|${EMPTY}|${ABSENT}", from: variables) == "|with space||${ABSENT}")
        #expect(ClaudeReadLaunch.filledIn("$HOME ${} ${1X} ${HOME", from: variables) == "$HOME ${} ${1X} ${HOME")
        #expect(["notes", "my-notes_2", String(repeating: "n", count: 64)].allSatisfy(ClaudeReadLaunch.serverName))
        #expect(["", "has space", "a.b", "a__b", "sprava", "ноти", String(repeating: "n", count: 65)].allSatisfy { !ClaudeReadLaunch.serverName($0) })
    }
}

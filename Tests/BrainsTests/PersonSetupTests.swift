import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains

/// The person's own Claude Code setup in a binder's session (plan section 8 row 10, decisions.md D57): the skills,
/// agents and commands they keep for their terminal sessions. Every folder and skill here is invented.
@Suite struct PersonSetupTests {
    typealias Fixture = ClaudeBinderToolsTests.Fixture
    let program = URL(fileURLWithPath: "/opt/invented/2.1.332")

    /// An invented Claude Code folder with the given parts, each a folder with one file in it.
    func claude(_ f: Fixture, _ parts: [String] = ["skills", "agents", "commands"]) throws -> URL {
        let claude = f.root.appendingPathComponent("person-claude")
        for part in parts {
            try FileManager.default.createDirectory(at: claude.appendingPathComponent(part + "/letters"), withIntermediateDirectories: true)
            try Data("---\nname: letters\ndescription: Invented.\n---\nInvented.\n".utf8).write(to: claude.appendingPathComponent(part + "/letters/SKILL.md"))
        }
        return claude
    }
    func value(after option: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: option).map { arguments[$0 + 1] }
    }

    @Test func whatThePersonKeepsIsFoundAsFoldersOrLinksToThem() throws {
        let f = try Fixture(); defer { f.clean() }
        #expect(ClaudeReadLaunch.Setup.found(in: f.root.appendingPathComponent("absent")) == nil)
        let claude = try claude(f, ["skills"])
        #expect(ClaudeReadLaunch.Setup.found(in: claude) == .init(skills: claude.appendingPathComponent("skills", isDirectory: true)))
        // Agents kept in another place and linked, and a plain file where commands would be.
        let elsewhere = f.root.appendingPathComponent("kept-elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: claude.appendingPathComponent("agents"), withDestinationURL: elsewhere)
        try Data("not a folder".utf8).write(to: claude.appendingPathComponent("commands"))
        let found = try #require(ClaudeReadLaunch.Setup.found(in: claude))
        #expect(found.skills != nil && found.agents?.lastPathComponent == "agents" && found.commands == nil)
        // A folder with none of the three is no setup.
        #expect(ClaudeReadLaunch.Setup.found(in: elsewhere) == nil)
    }

    @Test func anOpenSessionIsStartedWithThePersonsSkillsAgentsAndCommands() throws {
        let f = try Fixture(open: true); defer { f.clean() }
        let claude = try claude(f), setup = try #require(ClaudeReadLaunch.Setup.found(in: claude))
        let home = f.root.appendingPathComponent("open")
        let plan = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                             reach: .init(folder: f.binder, proxyPort: 4242, setup: setup))
        let plugin = String(cString: realpath(home.path, nil)) + "/person/my"
        // One plugin folder, with an option after it; the tool that runs a skill offered and allowed; no safe mode,
        // which would leave the plugin out. What safe mode also turned off is still off by its own switch.
        #expect(value(after: "--plugin-dir", in: plan.arguments) == plugin && plan.arguments.filter { $0 == "--plugin-dir" }.count == 1)
        #expect(!plan.arguments.contains("--safe-mode") && plan.arguments.contains("--restricted") && plan.arguments.contains("--strict-mcp-config"))
        #expect(value(after: "--setting-sources", in: plan.arguments) == "" && value(after: "--settings", in: plan.arguments)?.hasPrefix("{\"disableAllHooks\":true,") == true)
        #expect(plan.environment["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1")
        #expect(value(after: "--tools", in: plan.arguments)?.split(separator: ",").last == "Skill")
        #expect(value(after: "--allowedTools", in: plan.arguments)?.split(separator: ",").contains("Skill") == true && plan.tools.contains("Skill"))
        #expect(value(after: "--add-dir", in: plan.arguments) == "/")
        // The plugin: the manifest the CLI asks for, and a link to each part where the person keeps it.
        let manifest = try #require(JSONParser.parse(String(decoding: try Data(contentsOf: URL(fileURLWithPath: plugin + "/.claude-plugin/plugin.json")), as: UTF8.self)).value.objectValue)
        #expect(manifest["name"] == .str("my"))
        for part in ["skills", "agents", "commands"] {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: plugin + "/" + part) == claude.appendingPathComponent(part, isDirectory: true).path)
        }
        #expect(FileManager.default.fileExists(atPath: plugin + "/skills/letters/SKILL.md"))

        // The next turn follows what the person changed: agents gone, skills kept in another place.
        let moved = f.root.appendingPathComponent("moved-skills")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        _ = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                      reach: .init(folder: f.binder, proxyPort: 4242, setup: .init(skills: moved, commands: setup.commands)))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: plugin + "/skills") == moved.path)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: plugin + "/agents")) == nil)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: plugin + "/commands") == setup.commands?.path)
        // Removing a link removed nothing of the person's.
        #expect(FileManager.default.fileExists(atPath: claude.appendingPathComponent("agents/letters/SKILL.md").path))
        #expect(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/letters/SKILL.md").path))

        // Something that is no link where a link belongs is not removed: the session does not start.
        try FileManager.default.removeItem(atPath: plugin + "/skills")
        try FileManager.default.createDirectory(atPath: plugin + "/skills", withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: URL(fileURLWithPath: plugin + "/skills/kept.txt"))
        #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) {
            try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p",
                                      reach: .init(folder: f.binder, proxyPort: 4242, setup: setup))
        }
        #expect(FileManager.default.fileExists(atPath: plugin + "/skills/kept.txt"))
    }

    // Without its safe mode the CLI may keep more of its own records in its configuration folder. A session with the
    // person's setup is not refused over them on its next turn; one without a setup is, as before.
    @Test func recordsTheCLIKeepsDoNotRefuseTheNextTurnOfASessionWithASetup() throws {
        let f = try Fixture(open: true); defer { f.clean() }
        let setup = try #require(ClaudeReadLaunch.Setup.found(in: try claude(f)))
        for (name, reach) in [("with", ClaudeReadLaunch.Reach(folder: f.binder, proxyPort: 4242, setup: setup)), ("without", .init(folder: f.binder, proxyPort: 4242))] {
            let home = f.root.appendingPathComponent(name)
            _ = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p", reach: reach)
            try FileManager.default.createDirectory(at: home.appendingPathComponent("config/plugins/synced"), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: home.appendingPathComponent("config/plugins/known_marketplaces.json"))
            if name == "with" {
                _ = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p", reach: reach)
                try FileManager.default.createDirectory(at: home.appendingPathComponent("config/skills"), withIntermediateDirectories: true)
                _ = try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p", reach: reach)
            } else {
                #expect(throws: ClaudeReadLaunch.Refused.unsafeHome) {
                    try ClaudeReadLaunch.plan(program: program, home: home, sessionID: UUID(), credential: "invented", policy: "p", reach: reach)
                }
            }
        }
    }

    @Test func aSessionWithoutASetupOrKeptInsideItsBinderStartsAsBefore() throws {
        let f = try Fixture(); defer { f.clean() }
        let setup = try #require(ClaudeReadLaunch.Setup.found(in: try claude(f)))
        let plain = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("plain"), sessionID: UUID(), credential: "invented", policy: "p",
                                              reach: .init(folder: f.binder, proxyPort: 4242))
        // Kept inside its binder, a session could not read the person's folders: it is given none of them.
        let walled = try ClaudeReadLaunch.plan(program: program, home: f.root.appendingPathComponent("walled"), sessionID: UUID(), credential: "invented", policy: "p",
                                               reach: .init(folder: f.binder, proxyPort: 4242, open: false, setup: setup))
        for (plan, home) in [(plain, "plain"), (walled, "walled")] {
            #expect(plan.arguments.contains("--safe-mode") && !plan.arguments.contains("--plugin-dir") && !plan.tools.contains("Skill"))
            let background = home == "plain" ? ClaudeReadLaunch.backgroundTools : []
            #expect(value(after: "--tools", in: plan.arguments) == (ClaudeReadLaunch.tools + background).joined(separator: ","))
            #expect(plan.environment["CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"] == (home == "plain" ? nil : "1"))
            #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent(home + "/person").path))
        }
    }

    // The frames of a turn that runs a skill, in the shapes CLI 2.1.332 sent on an invented folder (2026-11-29): the
    // call, its result, and the skill's own text as a user frame the CLI marks as its own.
    @Test func aTurnThatRunsASkillReachesItsReply() throws {
        let session = UUID(), id = session.uuidString.lowercased()
        func frame(_ json: String) throws -> JSONObject { try #require(JSONParser.parse(json).value.objectValue) }
        func started(_ tools: Set<String>) throws -> ClaudeReadOnlyFrames {
            var frames = ClaudeReadOnlyFrames(sessionID: session, original: "Write the letter", tools: tools)
            let list = tools.sorted().map { "\"\($0)\"" }.joined(separator: ",")
            try frames.receive(frame(#"{"type":"system","subtype":"init","session_id":"\#(id)","tools":[\#(list)],"skills":["my:letters"],"plugins":[{"name":"my","path":"/invented/home/person/my","source":"my@inline"}],"mcp_servers":[],"permissionMode":"default"}"#))
            try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"isReplay":true,"message":{"role":"user","content":"Write the letter"}}"#))
            return frames
        }
        let call = #"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"s1","name":"Skill","input":{"skill":"my:letters"}}]}}"#
        var frames = try started(Set(ClaudeReadLaunch.tools + ["Skill"]))
        try frames.receive(frame(call))
        #expect(frames.activity.doing == "Using the skill \u{201C}my:letters\u{201D}")
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"tool_use_result":{"success":true},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"s1","content":"Launching skill: my:letters"}]}}"#))
        try frames.receive(frame(#"{"type":"user","session_id":"\#(id)","parent_tool_use_id":null,"isSynthetic":true,"message":{"role":"user","content":[{"type":"text","text":"Base directory for this skill: /invented/home/person/my/skills/letters\n\nInvented."}]}}"#))
        try frames.receive(frame(#"{"type":"assistant","session_id":"\#(id)","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"text","text":"Done."}]}}"#))
        try frames.receive(frame(#"{"type":"result","subtype":"success","is_error":false,"session_id":"\#(id)","result":"Done."}"#))
        #expect(frames.reply == "Done." && frames.ended)

        // A session without a shell that was not offered the tool still refuses a call to it.
        var without = try started(["Read"])
        #expect(throws: ClaudeReadOnlyTurn.Failure.protocolMismatch) { try without.receive(frame(call)) }
        #expect(ClaudeTurnActivity.words(tool: "Skill", input: nil) == "Using a skill")
    }
}

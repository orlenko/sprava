import Brains
import Foundation
import SpravaKit
import Testing
@testable import Services

/// What the person keeps for their own Claude Code sessions, in a binder's session (plan section 8 row 10,
/// decisions.md D57). Every folder and instruction here is invented; the person's own `~/.claude` is never read.
@Suite struct PersonClaudeSetupTests {
    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sprava-person-claude-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func theInstructionsAreTheFilesTextOrNothing() throws {
        let claude = try scratch(); defer { try? FileManager.default.removeItem(at: claude) }
        let file = claude.appendingPathComponent("CLAUDE.md")
        #expect(PersonClaudeSetup.instructions(in: claude) == nil)
        try Data("  \n\n".utf8).write(to: file)
        #expect(PersonClaudeSetup.instructions(in: claude) == nil)
        try Data("\nInvented rule: answer first.\n@other-invented.md\n\n".utf8).write(to: file)
        #expect(PersonClaudeSetup.instructions(in: claude) == "Invented rule: answer first.\n@other-invented.md")
        // Not text, and longer than any instructions file: left out whole.
        try Data([0xff, 0xfe, 0x00, 0xd8]).write(to: file)
        #expect(PersonClaudeSetup.instructions(in: claude) == nil)
        try Data(String(repeating: "Invented. ", count: PersonClaudeSetup.maximumInstructionBytes / 10 + 1).utf8).write(to: file)
        #expect(PersonClaudeSetup.instructions(in: claude) == nil)
        // A folder of that name is no instructions file.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(PersonClaudeSetup.instructions(in: claude) == nil)
        #expect(PersonClaudeSetup.folder(home: URL(fileURLWithPath: "/invented/home")).path == "/invented/home/.claude")
    }

    @Test func theFoldersAreTheOnesTheLaunchLinks() throws {
        let home = try scratch(); defer { try? FileManager.default.removeItem(at: home) }
        let claude = PersonClaudeSetup.folder(home: home)
        #expect(PersonClaudeSetup.launch(home: home) == nil)
        try FileManager.default.createDirectory(at: claude.appendingPathComponent("skills/letters"), withIntermediateDirectories: true)
        #expect(PersonClaudeSetup.launch(home: home) == ClaudeReadLaunch.Setup(skills: claude.appendingPathComponent("skills", isDirectory: true)))
    }

    @Test func thePluginsAreTheOnesInstalledForEveryProjectAndTurnedOn() throws {
        let home = try scratch(); defer { try? FileManager.default.removeItem(at: home) }
        let claude = PersonClaudeSetup.folder(home: home), cache = claude.appendingPathComponent("plugins/cache/invented-market")
        for name in ["letters/1.0.0", "charts/2.1.0", "off/1.0.0", "project/1.0.0", "my/1.0.0", "mystery/1.0.0"] { try FileManager.default.createDirectory(at: cache.appendingPathComponent(name), withIntermediateDirectories: true) }
        try Data("a file".utf8).write(to: cache.appendingPathComponent("file"))
        func entry(_ scope: String, _ path: String) -> String { #"[{"scope":"\#(scope)","installPath":"\#(cache.path)/\#(path)","version":"1"}]"# }
        let installed = #"""
        {"version":2,"plugins":{"letters@invented-market":\#(entry("user", "letters/1.0.0")),"charts@invented-market":\#(entry("user", "charts/2.1.0")),
          "off@invented-market":\#(entry("user", "off/1.0.0")),"project@invented-market":\#(entry("project", "project/1.0.0")),
          "gone@invented-market":\#(entry("user", "gone/1.0.0")),"file@invented-market":\#(entry("user", "file")),
          "my@invented-market":\#(entry("user", "my/1.0.0")),"mystery@invented-market":\#(entry("user", "mystery/1.0.0")),
          "relative@invented-market":[{"scope":"user","installPath":"plugins/cache"}],"odd@invented-market":"not a list"}}
        """#
        try Data(installed.utf8).write(to: claude.appendingPathComponent("plugins/installed_plugins.json"))
        // Installed, and no switch recorded: none is loaded.
        #expect(PersonClaudeSetup.plugins(in: claude).isEmpty)
        let on = ["letters", "charts", "project", "gone", "file", "relative", "odd", "my", "mystery"].map { #""\#($0)@invented-market":true"# }.joined(separator: ",")
        try Data(#"{"theme":"invented","hooks":{"Stop":[]},"enabledPlugins":{\#(on),"off@invented-market":false,"never-installed@invented-market":true}}"#.utf8).write(to: claude.appendingPathComponent("settings.json"))
        // Not the one for a single project, the ones whose folder is gone or no folder, the one switched off, nor
        // the one that would take the name `my`.
        let expected = ["charts/2.1.0", "letters/1.0.0", "mystery/1.0.0"].map { cache.appendingPathComponent($0, isDirectory: true) }
        #expect(PersonClaudeSetup.plugins(in: claude) == expected)
        #expect(PersonClaudeSetup.launch(home: home) == ClaudeReadLaunch.Setup(plugins: expected))
        // A record that is not JSON, or is a folder, gives none.
        try Data("{not json".utf8).write(to: claude.appendingPathComponent("settings.json"))
        #expect(PersonClaudeSetup.plugins(in: claude).isEmpty && PersonClaudeSetup.launch(home: home) == nil)
    }

    @Test func theServersAreTheOnesAddedForEveryProject() throws {
        let home = try scratch(); defer { try? FileManager.default.removeItem(at: home) }
        let record = PersonClaudeSetup.record(home: home)
        #expect(record.path == home.path + "/.claude.json" && PersonClaudeSetup.servers(in: record).entries.isEmpty)
        // The record holds much else: an account, and servers added for one project only. With no binder named, only
        // the servers for every project are taken, as written.
        try Data(#"""
        {"oauthAccount":{"emailAddress":"invented@example.invalid"},"numStartups":7,
         "mcpServers":{"notes":{"type":"stdio","command":"npx","args":["-y","invented-notes-server"],"env":{"NOTES_SETTING":"invented-value"}},
                       "far":{"type":"http","url":"https://mcp.example.invalid/mcp"}},
         "projects":{"/invented/project":{"mcpServers":{"only-here":{"command":"one"}}}}}
        """#.utf8).write(to: record)
        let servers = PersonClaudeSetup.servers(in: record)
        #expect(servers.keys == ["notes", "far"] && servers["notes"]?["env"]?["NOTES_SETTING"] == .str("invented-value"))
        let setup = try #require(PersonClaudeSetup.launch(home: home))
        #expect(setup.servers == servers && setup.plugins.isEmpty && setup.skills == nil)
        // Described, the setup names no server and none of its settings.
        #expect(!"\(setup)".contains("notes") && !"\(setup)".contains("invented"))
        for bad in [#"{"mcpServers":["notes"]}"#, #"["mcpServers"]"#, "{", ""] {
            try Data(bad.utf8).write(to: record)
            #expect(PersonClaudeSetup.servers(in: record).entries.isEmpty)
        }
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
        #expect(PersonClaudeSetup.servers(in: record).entries.isEmpty && PersonClaudeSetup.launch(home: home) == nil)
    }

    /// A session started in a folder from a terminal also has the servers the person added for that folder alone and
    /// the ones the folder names in its `.mcp.json` (plan section 8 row 10).
    @Test func aBindersFolderBringsItsOwnServersAheadOfTheOnesForEveryProject() throws {
        let home = try scratch(); defer { try? FileManager.default.removeItem(at: home) }
        let binder = home.appendingPathComponent("Invented binder", isDirectory: true), record = PersonClaudeSetup.record(home: home)
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: false)
        try Data(#"""
        {"mcpServers":{"notes":{"command":"everywhere"},"far":{"type":"http","url":"https://mcp.example.invalid/mcp"}},
         "projects":{"BINDER":{"mcpServers":{"notes":{"command":"here"},"desk":{"command":"added"}},"disabledMcpjsonServers":["off"]},
                     "/invented/other":{"mcpServers":{"elsewhere":{"command":"one"}}}}}
        """#.replacingOccurrences(of: "BINDER", with: binder.path).utf8).write(to: record)
        let named = binder.appendingPathComponent(".mcp.json")
        try Data(#"{"mcpServers":{"desk":{"command":"named"},"shelf":{"command":"shelf","env":{"SHELF":"${HOME}/invented"}},"off":{"command":"off"}}}"#.utf8).write(to: named)

        // For a name used twice the folder's own entry wins, then the folder's file, then the one for every project;
        // a server the person turned off for the folder stays off.
        let servers = PersonClaudeSetup.servers(in: record, binder: binder)
        #expect(servers.keys == ["notes", "desk", "shelf", "far"])
        #expect(servers["notes"]?["command"] == .str("here") && servers["desk"]?["command"] == .str("added"))
        #expect(servers["shelf"]?["env"]?["SHELF"] == .str("${HOME}/invented"))
        #expect(PersonClaudeSetup.launch(binder: binder, home: home)?.servers == servers)
        // The same folder reached through a link is the same folder.
        let link = home.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binder)
        #expect(PersonClaudeSetup.servers(in: record, binder: link).keys == ["notes", "desk", "shelf", "far"])
        // No binder, or another folder: neither this folder's entry nor its file.
        #expect(PersonClaudeSetup.servers(in: record).keys == ["notes", "far"])
        #expect(PersonClaudeSetup.servers(in: record, binder: home).keys == ["notes", "far"])
        #expect(PersonClaudeSetup.launch(home: home)?.servers.keys == ["notes", "far"])

        // A file that is no JSON object, or no file, names no server; the rest still come.
        for bad in [#"{"mcpServers":["shelf"]}"#, #"["mcpServers"]"#, "{", ""] {
            try Data(bad.utf8).write(to: named)
            #expect(PersonClaudeSetup.servers(in: record, binder: binder).keys == ["notes", "desk", "far"])
        }
        try FileManager.default.removeItem(at: named)
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: false)
        #expect(PersonClaudeSetup.servers(in: record, binder: binder).keys == ["notes", "desk", "far"])
        // With no record at all the folder's file is enough.
        try FileManager.default.removeItem(at: named)
        try FileManager.default.removeItem(at: record)
        try Data(#"{"mcpServers":{"shelf":{"command":"shelf"}}}"#.utf8).write(to: named)
        #expect(PersonClaudeSetup.launch(binder: binder, home: home)?.servers.keys == ["shelf"])
    }

    @Test func theSessionsRulesComeFirstAndThePersonsInstructionsAfterThem() {
        let plain = ClaudeConversationPolicy.session(todos: true)
        #expect(ClaudeConversationPolicy.session(todos: true, person: nil) == plain)
        let told = ClaudeConversationPolicy.session(todos: true, person: "Invented rule: answer first.")
        #expect(told.hasPrefix(plain))
        let added = String(told.dropFirst(plain.count))
        #expect(added.contains("----- the person's instructions -----\nInvented rule: answer first.\n----- end of the person's instructions -----"))
        #expect(added.contains("keep to the rules above where the two differ") && added.contains("\"my:\""))
    }

    @Test func aTurnWithToolsIsGivenThePersonsInstructionsAndOneWithoutIsNot() async throws {
        let c = try await ClaudeTodoToolsTests.Conversation(person: "Invented rule: answer first.")
        _ = try await c.turn { _ in }
        let policy = try #require(c.engine.lock.withLock { c.engine.policies.last })
        #expect(policy.contains("Return only one JSON object") && policy.hasSuffix("Invented rule: answer first.\n----- end of the person's instructions -----"))
        // A session with no file tools is no terminal session: it reads nothing of the person's setup.
        let d = try await ClaudeTodoToolsTests.Conversation(files: false, person: "Invented rule: answer first.")
        _ = try await d.turn { _ in }
        let without = try #require(d.engine.lock.withLock { d.engine.policies.last })
        #expect(!without.contains("Invented rule"))
        // With nothing to give, the policy is the session's own.
        let e = try await ClaudeTodoToolsTests.Conversation()
        _ = try await e.turn { _ in }
        #expect(try #require(e.engine.lock.withLock { e.engine.policies.last }) == ClaudeConversationPolicy.session(todos: true))
    }
}

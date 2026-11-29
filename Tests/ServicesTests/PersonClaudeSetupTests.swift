import Brains
import Foundation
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
        let claude = try scratch(); defer { try? FileManager.default.removeItem(at: claude) }
        #expect(PersonClaudeSetup.launch(in: claude) == nil)
        try FileManager.default.createDirectory(at: claude.appendingPathComponent("skills/letters"), withIntermediateDirectories: true)
        #expect(PersonClaudeSetup.launch(in: claude) == ClaudeReadLaunch.Setup(skills: claude.appendingPathComponent("skills", isDirectory: true)))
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

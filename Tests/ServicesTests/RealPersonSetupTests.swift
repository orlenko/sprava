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
@Suite(.enabled(if: ["SPRAVA_REAL_CLAUDE", "SPRAVA_REAL_PERSON_SETUP"].allSatisfy { ProcessInfo.processInfo.environment[$0]?.isEmpty == false }), .serialized)
struct RealPersonSetupTests {
    @Test func aSessionWithThePersonsOwnSetupStarts() throws {
        let setup = try #require(PersonClaudeSetup.launch(), "this Mac's person keeps nothing for Claude Code that a session loads")
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        let root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent("real-person-setup-\(UUID().uuidString)")
        let binder = root.appendingPathComponent("invented-binder")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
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
        let down = servers.filter { $0.value != "connected" }.keys.sorted()
        #expect(down.isEmpty, "servers of the person's that did not connect: \(down)")
    }
}

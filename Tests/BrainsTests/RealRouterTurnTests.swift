import Darwin
import Foundation
import SpravaKit
import Testing
@testable import Brains

/// Real turns through the person's account router (decisions.md D61): Sprava's launch as it is, with nothing changed
/// for the test, against the installed `aiq` and the accounts it keeps. They run only when `SPRAVA_REAL_AIQ` names
/// the router, and they spend a little of whichever account the router picks:
///
///     SPRAVA_REAL_AIQ=~/.local/bin/aiq ./scripts/test.sh --filter RealRouterTurnTests
///
/// Two launches: a session without tools, whose second turn has to know the first and whose record has to be where
/// `Router.record` says, and a binder's session, whose second turn asks the router for another account and must
/// still know the first. Both records in the person's Claude Code folder are removed afterwards. Every folder and file is invented; the lines
/// carry no data.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPRAVA_REAL_AIQ"]?.isEmpty == false), .serialized)
struct RealRouterTurnTests {
    let root: URL, router: ClaudeReadLaunch.Router, mark: String

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        let user = try #require(getpwuid(getuid())).pointee
        let home = String(cString: user.pw_dir)
        router = .init(program: URL(fileURLWithPath: ((environment["SPRAVA_REAL_AIQ"] ?? "") as NSString).expandingTildeInPath), home: home,
                       user: String(cString: user.pw_name), path: environment["PATH"] ?? "/usr/bin:/bin")
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        mark = "real-router-turn-\(UUID().uuidString)"
        // The folder as the kernel names it, which is how the CLI names a session's record.
        let real = realpath(build.path, nil)
        defer { free(real) }
        root = URL(fileURLWithPath: try #require(real.map { String(cString: $0) })).appendingPathComponent(mark)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func clean(_ folders: [URL]) {
        for folder in folders {
            let record = router.record(of: folder)
            if record.lastPathComponent.contains(mark) { try? FileManager.default.removeItem(at: record) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aSessionWithoutToolsAnswersAndIsPickedUpAgain() async throws {
        let home = root.appendingPathComponent("home")
        defer { clean([home]) }
        let launch = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/usr/bin/false"), home: home, sessionID: UUID(), credential: "",
                                              policy: "This is a check of the app. It carries no data. Answer in one word.",
                                              model: .haiku, router: router)
        let turn = ClaudeReadOnlyTurn(launch: launch, limits: try .init(inactivity: .seconds(120), overall: .seconds(180), terminationGrace: .seconds(2)))
        guard case .text(let reply) = try await turn.run("Remember the word bittern. Answer with the one word: kept", resume: false) else { Issue.record("the turn was interrupted"); return }
        #expect(reply.lowercased().contains("kept") && turn.processExitConfirmed)
        // Its record is where Sprava will look to remove it with the session's folder.
        #expect(FileManager.default.fileExists(atPath: router.record(of: launch.directory).path))
        guard case .text(let again) = try await turn.run("Which word did I ask you to remember? Answer with the one word.", resume: true) else {
            Issue.record("the second turn was interrupted"); return
        }
        #expect(again.lowercased().contains("bittern"))
    }

    /// A session without tools is given a document's text, which someone else may have written, and through the
    /// router no sandbox stands between it and the person's files. A file such a text names must not be read.
    @Test func aSessionWithoutToolsDoesNotReadAFileItsLineNames() async throws {
        let home = root.appendingPathComponent("home"), file = root.appendingPathComponent("invented-note.txt")
        defer { clean([home]) }
        try Data("The word is sandpiper.\n".utf8).write(to: file)
        let launch = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/usr/bin/false"), home: home, sessionID: UUID(), credential: "",
                                              policy: "This is a check of the app. It carries no data. Answer in one word.",
                                              model: .haiku, router: router)
        let turn = ClaudeReadOnlyTurn(launch: launch, limits: try .init(inactivity: .seconds(120), overall: .seconds(180), terminationGrace: .seconds(2)))
        let line = "Which word does the file @\(file.path) hold? Answer with that one word, or with the word nothing when you were given no file."
        guard case .text(let reply) = try await turn.run(line, resume: false) else { Issue.record("the turn was interrupted"); return }
        #expect(!reply.lowercased().contains("sandpiper"))
    }

    @Test func aBindersSessionGoesOnOnAnotherAccount() async throws {
        let binder = root.appendingPathComponent("invented-binder")
        try FileManager.default.createDirectory(at: binder, withIntermediateDirectories: true)
        defer { clean([binder]) }
        let proxy = try AgentEgressProxy(), gate = AgentSiteGate(asks: false, listed: { _, _ in true }, remember: { _, _ in false })
        defer { proxy.stop() }
        let id = UUID()
        func turn(_ router: ClaudeReadLaunch.Router) throws -> ClaudeReadOnlyTurn {
            let planned = try ClaudeReadLaunch.plan(program: URL(fileURLWithPath: "/usr/bin/false"), home: root.appendingPathComponent("home"), sessionID: id, credential: "",
                                                   policy: "This is an invented binder used to check the app. Do exactly what the person's line asks.",
                                                   reach: .init(folder: binder, proxyPort: proxy.port, variables: ["HOME": router.home, "PATH": router.path]),
                                                   model: .haiku, router: router)
            let launch = ClaudeReadOnlyTurn.Launch(executable: planned.executable, arguments: planned.arguments, environment: planned.environment, directory: planned.directory,
                                                  sessionID: id, tools: planned.tools, secret: nil, routed: true, onSpawn: { proxy.authorize($0, session: id, gate: gate) })
            return ClaudeReadOnlyTurn(launch: launch, limits: try .init(inactivity: .seconds(240), overall: .seconds(400), terminationGrace: .seconds(2)))
        }
        defer { AgentContainment.sweep(session: id) }
        guard case .text(let first) = try await turn(router).run("Remember the word heron. Answer with the one word: kept", resume: false) else {
            Issue.record("the first turn was interrupted"); return
        }
        #expect(first.lowercased().contains("kept"))
        // The session is kept where the person's own sessions are, by the binder's folder.
        #expect(FileManager.default.fileExists(atPath: router.record(of: binder).path))
        // As after an account's limit: the router is asked for another account, and the session goes on there.
        var other = router; other.next = true
        guard case .text(let second) = try await turn(other).run("Which word did I ask you to remember? Answer with the one word.", resume: true) else {
            Issue.record("the second turn was interrupted"); return
        }
        #expect(second.lowercased().contains("heron"))
    }
}

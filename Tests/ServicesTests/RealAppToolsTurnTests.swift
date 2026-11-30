import BinderFormat
import BinderStore
import CaptureTestSupport
import Darwin
import Foundation
import SpravaKit
import SpravaTestSupport
import Testing
@testable import Brains
@testable import Services

/// One real turn with what the app itself gives a binder's session: every one of Sprava's own tools (the to-do and
/// document tools and the browser's), the session's rules as `ClaudeConversationPolicy` writes them, and the
/// person's line as the app wraps it, against the installed Claude Code and the model, on an adopted invented
/// binder. The model's service checks every tool's description and schema before it answers, so one it refuses
/// would fail every turn in every binder; here that shows before a build is installed. The turn adds a to-do, which
/// has to arrive in the binder through the same writer the app uses.
///
/// Like `RealCLITurnTests` in BrainsTests it runs only when `SPRAVA_REAL_CLAUDE` names the program and
/// `SPRAVA_REAL_CLAUDE_SIGNED_IN` names a signed-in Claude Code configuration folder, spends a little of that
/// account, and differs from the app in the same three things for the sign-in (that folder, the person's home and
/// their user name instead of Sprava's token on a pipe). `SPRAVA_REAL_CLAUDE_MODEL` chooses the model.
@Suite(.enabled(if: ["SPRAVA_REAL_CLAUDE", "SPRAVA_REAL_CLAUDE_SIGNED_IN"].allSatisfy { ProcessInfo.processInfo.environment[$0]?.isEmpty == false }), .serialized)
struct RealAppToolsTurnTests {
    @Test func aRealTurnWithTheAppsOwnToolsAndRulesAddsAToDo() async throws {
        let environment = ProcessInfo.processInfo.environment
        let s = try pSetup()
        let binderTurn = try ClaudeTodoToolsTests.Turn(s)
        let tools = ClaudeBrowser(pickup: 5, doing: 5, absent: 5).appTools(with: binderTurn.tools.appTools)

        let configuration = URL(fileURLWithPath: ((environment["SPRAVA_REAL_CLAUDE_SIGNED_IN"] ?? "") as NSString).expandingTildeInPath)
        let program = URL(fileURLWithPath: ((environment["SPRAVA_REAL_CLAUDE"] ?? "") as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
        let mark = "real-app-tools-\(UUID().uuidString)"
        let root = URL(fileURLWithPath: String(cString: realpath(build.path, nil))).appendingPathComponent(mark)
        let folder = URL(fileURLWithPath: String(cString: realpath(s.folder.path, nil)))
        // The CLI names a folder's record under `projects` by its path, every character but letters and digits a dash.
        let record = configuration.appendingPathComponent("projects/" + String(folder.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }))
        let temporary = String(cString: realpath(FileManager.default.temporaryDirectory.path, nil))
        let session = UUID()
        let proxy = try AgentEgressProxy(), gate = AgentSiteGate(asks: false, listed: { _, _ in true }, remember: { _, _ in false })
        defer {
            AgentContainment.sweep(session: session)
            proxy.stop()
            try? FileManager.default.removeItem(at: root)
            // The binder is a fixture this test made in the temporary folder, so its record is this test's alone.
            if folder.path.hasPrefix(temporary + "/") { try? FileManager.default.removeItem(at: record) }
        }
        let user = try #require(getpwuid(getuid())).pointee
        let person = String(cString: user.pw_dir)
        let model = ClaudeReadLaunch.Model(rawValue: environment["SPRAVA_REAL_CLAUDE_MODEL"] ?? "") ?? .haiku
        let planned = try ClaudeReadLaunch.plan(program: program, home: root.appendingPathComponent("home"), sessionID: session, credential: "invented-not-a-token",
                                                policy: ClaudeConversationPolicy.session(todos: true),
                                                reach: .init(folder: folder, proxyPort: proxy.port, variables: ["HOME": person, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
                                                appTools: tools, model: model)
        var given = planned.environment
        given["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] = nil
        given["CLAUDE_CONFIG_DIR"] = configuration.path
        given["HOME"] = person
        given["USER"] = String(cString: user.pw_name)
        let launch = ClaudeReadOnlyTurn.Launch(executable: planned.executable, arguments: planned.arguments, environment: given, directory: planned.directory,
                                               sessionID: session, tools: planned.tools, secret: nil, appTools: tools,
                                               onSpawn: { proxy.authorize($0, session: session, gate: gate) })
        let turn = ClaudeReadOnlyTurn(launch: launch, limits: try ClaudeNativeConversation.workingLimits())

        let line = ClaudeConversationPolicy.message("Add a to-do titled Invented errand. Then answer with the one word: added",
                                                    revision: ClaudeConversationPolicy.revision(of: folder), history: [])
        guard case .text(let reply) = try await turn.run(line, resume: false) else { Issue.record("the turn was interrupted"); return }
        #expect(binderTurn.item("Invented errand") != nil, "the to-do did not reach the binder; the reply: \(reply)")
        #expect(turn.processExitConfirmed)
    }
}
